"""Exercise ownership discovery and cleanup authorization in isolated application trees."""
import contextlib
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from macpulse_apps import ApplicationCleaner, identity, unlinked_path


class ApplicationCleanerTests(unittest.TestCase):
    def setUp(self):
        (ROOT / '.build').mkdir(exist_ok=True)
        temporary = tempfile.TemporaryDirectory(prefix='app-cleaner-fixture-', dir=ROOT / '.build')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.home = self.root / 'Home'
        self.applications = self.home / 'Applications'
        self.applications.mkdir(parents=True)
        self.system_library = self.home / 'SystemLibrary'
        self.system_library.mkdir()
        self.data = self.home / 'Library/Application Support/MacPulse'
        self.cleaner = self.new_cleaner()
        # Even a fixture scan never launches codesign or reads actual user files.
        self.entitlement_parser = ApplicationCleaner._entitlements
        self.codesign = mock.patch.object(ApplicationCleaner, '_entitlements', return_value=[])
        self.codesign.start()
        self.addCleanup(self.codesign.stop)

    def new_cleaner(self, **kwargs):
        return ApplicationCleaner(self.home, self.data, app_roots=[self.applications],
                                  system_library=self.system_library,
                                  engine_cache=ROOT / '.build', **kwargs)

    def plist(self, path, body):
        path = Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(plistlib.dumps(body))
        return path

    def app(self, name='Editor', bundle_id='com.fixture.Editor', *, parent=None, display=None):
        root = (parent or self.applications) / (name + '.app')
        self.plist(root / 'Contents/Info.plist', {
            'CFBundleIdentifier': bundle_id, 'CFBundleName': display or name,
            'CFBundleShortVersionString': '2.7', 'CFBundleExecutable': name})
        return root

    def file(self, name, *, location='Caches', contents=b'fixture contents'):
        path = self.home / 'Library' / location / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents)
        return path

    def directory(self, name, *, location='Caches'):
        path = self.home / 'Library' / location / name
        path.mkdir(parents=True, exist_ok=True)
        (path / 'content').write_bytes(b'fixture content')
        return path

    @staticmethod
    def by_path(result):
        return {Path(item['path']): item for item in result['items']}

    def test_inventory_reads_nested_and_linked_app_metadata_but_never_allows_removing_alias(self):
        first = self.app(display='Friendly Editor')
        category = self.applications / 'Tools'
        second = self.app('Second', 'net.fixture.Second', parent=category)
        (self.applications / 'Broken.app').mkdir()
        (self.applications / 'Linked.app').symlink_to(first, target_is_directory=True)
        inventory = self.cleaner.inventory()
        self.assertTrue(inventory['ok'])
        apps = {app['path']: app for app in inventory['apps']}
        linked = self.applications / 'Linked.app'
        self.assertEqual(set(apps), {str(first), str(second), str(linked)})
        self.assertTrue(apps[str(linked)]['protected'])
        self.assertTrue(apps[str(linked)]['linked'])
        self.assertEqual(apps[str(linked)]['attribution_path'], str(first))
        self.assertEqual(apps[str(first)]['name'], 'Friendly Editor')
        self.assertEqual(apps[str(first)]['bundle_id'], 'com.fixture.Editor')
        self.assertEqual(apps[str(first)]['version'], '2.7')

    def test_exact_bundle_id_cache_and_preferences_have_evidence_and_deliberate_defaults(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        preferences = self.file('com.fixture.Editor.plist', location='Preferences')
        unrelated = self.directory('com.foreign.Other')
        scan = self.cleaner.scan(app)
        items = self.by_path(scan)
        self.assertIn(app, items)
        self.assertIn(cache, items)
        self.assertIn(preferences, items)
        self.assertNotIn(unrelated, items)
        self.assertTrue(items[app]['default_selected'])
        self.assertTrue(items[cache]['default_selected'])
        self.assertFalse(items[preferences]['default_selected'])
        self.assertEqual(items[cache]['confidence'], 'high')
        self.assertTrue(items[cache]['evidence'])
        validated = self.cleaner.validate(scan['scan_id'], [items[cache]['id']])
        self.assertEqual([i['path'] for i in validated['items']], [str(cache)])

    def test_uuid_container_is_discovered_by_metadata_not_name(self):
        app = self.app()
        container = self.directory('2B83719D-AD93-4B24-9384-75F040D432AA', location='Containers')
        self.plist(container / '.com.apple.containermanagerd.metadata.plist',
                   {'MCMMetadataIdentifier': 'com.fixture.Editor'})
        item = self.by_path(self.cleaner.scan(app))[container]
        self.assertEqual(item['confidence'], 'high')
        self.assertEqual(item['kind'], '沙盒数据')
        self.assertFalse(item['default_selected'], 'user data requires explicit selection')
        self.assertTrue(any('MCMMetadataIdentifier' in e for e in item['evidence']))

    def test_deep_fuzzy_candidates_are_optional_and_never_selected_by_default(self):
        app = self.app('Sketch Pilot', 'com.fixture.SketchPilot')
        fuzzy = self.directory('sketchpilot-old-cache')
        shallow = self.by_path(self.new_cleaner().scan(app, deep=False))
        self.assertNotIn(fuzzy, shallow)
        deep = self.by_path(self.new_cleaner().scan(app, deep=True))
        self.assertIn(fuzzy, deep)
        self.assertEqual(deep[fuzzy]['confidence'], 'low')
        self.assertFalse(deep[fuzzy]['default_selected'])

    def test_original_vendor_parent_candidate_is_preserved_and_marked_shared(self):
        app = self.app('Editor', 'com.acmevendor.Editor')
        vendor = self.directory('AcmeVendor', location='Application Support')
        exact_child = vendor / 'com.acmevendor.Editor'
        exact_child.mkdir()
        (exact_child / 'database').write_bytes(b'app owned')
        result = self.cleaner.scan(app)
        items = self.by_path(result)
        self.assertTrue(items[vendor]['shared'])
        self.assertFalse(items[vendor]['can_select'])
        self.assertNotIn(exact_child, items, 'the original finder promotes the depth-2 match to its vendor parent')
        self.assertEqual(set(result['engine_paths']), {str(p) for p in items})
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [items[vendor]['id']])
        self.assertEqual(result['total_bytes'], items[app]['bytes'] + items[vendor]['bytes'])

    def test_declared_group_containers_are_retained_as_shared(self):
        app = self.app()
        group = self.directory('TEAM.fixture.shared', location='Group Containers')
        with mock.patch.object(ApplicationCleaner, '_entitlements', return_value=['TEAM.fixture.shared']):
            scan = self.cleaner.scan(app)
        item = self.by_path(scan)[group]
        self.assertTrue(item['shared'])
        self.assertFalse(item['can_select'])
        with self.assertRaises(ValueError):
            self.cleaner.validate(scan['scan_id'], [item['id']])

    def test_snapshot_removes_child_of_selected_parent_and_does_not_double_count(self):
        app = self.app()
        parent = self.directory('com.fixture.Editor')
        child = parent / 'nested-cache'
        child.mkdir()
        self.cleaner.deadline = time.monotonic() + 30
        outer = self.cleaner._item(parent, '缓存', 'high', ['test ownership'])
        inner = self.cleaner._item(child, '缓存', 'high', ['nested ownership'])
        result = self.cleaner._save(self.cleaner._app(app), [inner, outer])
        self.assertEqual([item['path'] for item in result['items']], [str(parent)])
        self.assertEqual(result['total_bytes'], outer['bytes'])

    def test_validation_counts_a_selected_directory_and_its_selected_child_once(self):
        app = self.app()
        parent = self.directory('com.fixture.Editor')
        child = parent / 'nested-cache'
        child.mkdir()
        (child / 'blob').write_bytes(b'x' * 20000)
        original = self.cleaner._discover
        def with_nested_candidate(*args):
            result = original(*args)
            result['paths'] = list(result['paths']) + [str(child)]
            return result
        with mock.patch.object(self.cleaner, '_discover', side_effect=with_nested_candidate):
            result = self.cleaner.scan(app)
        items = self.by_path(result)
        self.assertIn(child, items)      # the engine's own list is kept as is, nested entries included
        outer, inner = items[parent], items[child]
        self.assertTrue(outer['can_select'] and inner['can_select'])
        plan = self.cleaner.validate(result['scan_id'], [inner['id'], outer['id']])
        self.assertEqual([i['path'] for i in plan['items']], [str(child), str(parent)])
        self.assertEqual(plan['total_bytes'], outer['bytes'])
        self.assertEqual(self.cleaner.validate(result['scan_id'], [inner['id']])['total_bytes'], inner['bytes'])

    def test_system_application_and_root_services_are_protected(self):
        system_app = self.app('Builtin', 'com.apple.Fixture')
        cache = self.directory('com.apple.Fixture')
        items = self.by_path(self.cleaner.scan(system_app))
        self.assertFalse(items[system_app]['can_select'])
        self.assertFalse(items[cache]['can_select'])
        normal = self.app()
        service = self.plist(self.system_library / 'LaunchDaemons/com.fixture.Editor.plist',
                             {'Program': str(normal / 'Contents/MacOS/Editor')})
        service_item = self.by_path(self.new_cleaner().scan(normal))[service]
        self.assertTrue(service_item['protected'])
        self.assertFalse(service_item['can_select'])

    def test_user_launchagent_is_read_only_until_official_uninstaller_unregisters_it(self):
        app = self.app()
        agent = self.plist(self.home / 'Library/LaunchAgents/com.fixture.Editor.plist',
                           {'ProgramArguments': [str(app / 'Contents/MacOS/Editor'), '--background']})
        result = self.cleaner.scan(app)
        item = self.by_path(result)[agent]
        self.assertTrue(item['protected'])
        self.assertFalse(item['can_select'])
        self.assertFalse(item['default_selected'])
        self.assertTrue(any('卸载' in text for text in item['evidence']))
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_candidate_containing_macpulse_owned_data_is_protected(self):
        app = self.app()
        container = self.directory('Editor', location='Application Support')
        owned = container / 'MacPulseData'
        owned.mkdir()
        cleaner = self.new_cleaner(excluded=[owned])
        result = cleaner.scan(app)
        item = self.by_path(result)[container]
        self.assertTrue(item['protected'])
        self.assertFalse(item['can_select'])
        with self.assertRaises(ValueError):
            cleaner.validate(result['scan_id'], [item['id']])

    def test_embedded_helper_index_does_not_widen_original_discovery(self):
        app = self.app()
        helper_id = 'net.othercompany.Worker'
        self.plist(app / 'Contents/XPCServices/Worker.xpc/Contents/Info.plist',
                   {'CFBundleIdentifier': helper_id})
        cache = self.directory(helper_id)
        container = self.directory('6D9A4023-DFD7-424A-BABF-C15F219B4B93', location='Containers')
        self.plist(container / '.com.apple.containermanagerd.metadata.plist',
                   {'MCMMetadataIdentifier': helper_id})
        result = self.cleaner.scan(app)
        items = self.by_path(result)
        self.assertNotIn(cache, items)
        self.assertNotIn(container, items)
        self.assertIn(helper_id.casefold(), self.cleaner._installed_identifiers([self.cleaner._app(app)]))

    def test_embedded_helper_shared_with_another_app_is_protected(self):
        first = self.app('First', 'com.firstvendor.First')
        second = self.app('Second', 'com.secondvendor.Second')
        for app in (first, second):
            self.plist(app / 'Contents/XPCServices/Shared.xpc/Contents/Info.plist',
                       {'CFBundleIdentifier': 'net.sharedvendor.Worker'})
        cache = self.directory('net.sharedvendor.Worker')
        with mock.patch.object(ApplicationCleaner, '_entitlements', return_value=['net.sharedvendor.Worker']):
            result = self.cleaner.scan(first)
        item = self.by_path(result)[cache]
        self.assertTrue(item['shared'])
        self.assertFalse(item['can_select'])

    def test_app_installed_after_scan_cannot_claim_a_shared_embedded_helper_cache(self):
        first = self.app('First', 'com.firstvendor.First')
        self.plist(first / 'Contents/XPCServices/Shared.xpc/Contents/Info.plist',
                   {'CFBundleIdentifier': 'net.sharedvendor.Worker'})
        cache = self.directory('net.sharedvendor.Worker')
        with mock.patch.object(ApplicationCleaner, '_entitlements', return_value=['net.sharedvendor.Worker']):
            result = self.cleaner.scan(first)
        second = self.app('Second', 'com.secondvendor.Second')
        self.plist(second / 'Contents/XPCServices/Shared.xpc/Contents/Info.plist',
                   {'CFBundleIdentifier': 'net.sharedvendor.Worker'})
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [self.by_path(result)[cache]['id']])

    def test_group_container_exact_bundle_match_still_cannot_be_selected(self):
        app = self.app()
        group = self.directory('com.fixture.Editor', location='Group Containers')
        result = self.cleaner.scan(app)
        item = self.by_path(result)[group]
        self.assertTrue(item['shared'])
        self.assertFalse(item['can_select'])
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_unknown_or_tampered_scan_and_item_ids_are_rejected(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        for scan_id in ('../bad', '', '0' * 32):
            with self.subTest(scan_id=scan_id), self.assertRaises(ValueError):
                self.cleaner.validate(scan_id, [item['id']])
        for ids in ([], ['forged-item-id'], None, 'invalid-list', [1]):
            with self.subTest(ids=ids), self.assertRaises(ValueError):
                self.cleaner.validate(result['scan_id'], ids)
        snapshot = self.cleaner.sessions / (result['scan_id'] + '.json')
        body = json.loads(snapshot.read_text())
        body['scan_id'] = 'f' * 32
        snapshot.write_text(json.dumps(body))
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_changed_mtime_and_replaced_inode_invalidate_snapshot(self):
        app = self.app()
        cache = self.file('com.fixture.Editor.log', location='Logs')
        result = self.cleaner.scan(app)
        selected = self.by_path(result)[cache]['id']
        original = cache.stat()
        os.utime(cache, ns=(original.st_atime_ns, original.st_mtime_ns + 1_000_000))
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [selected])
        second = self.new_cleaner()
        result = second.scan(app)
        previous = cache.stat()
        replacement = cache.with_name('replacement')
        replacement.write_bytes(cache.read_bytes())
        os.utime(replacement, ns=(previous.st_atime_ns, previous.st_mtime_ns))
        os.replace(replacement, cache)
        self.assertNotEqual(cache.stat().st_ino, previous.st_ino)
        with self.assertRaises(ValueError):
            second.validate(result['scan_id'], [self.by_path(result)[cache]['id']])

    def test_symlink_parent_cannot_retarget_an_existing_scan(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        result = self.cleaner.scan(app)
        selected = self.by_path(result)[cache]['id']
        parent = cache.parent
        moved = parent.with_name('OriginalCaches')
        parent.rename(moved)
        parent.symlink_to(moved, target_is_directory=True)
        self.assertFalse(unlinked_path(cache))
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [selected])

    def test_expired_or_insecure_snapshot_is_rejected(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        result = self.cleaner.scan(app)
        selected = self.by_path(result)[cache]['id']
        snapshot = self.cleaner.sessions / (result['scan_id'] + '.json')
        self.assertEqual(stat.S_IMODE(snapshot.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(snapshot.parent.stat().st_mode), 0o700)
        snapshot.chmod(0o644)
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [selected])
        snapshot.chmod(0o600)
        with mock.patch('macpulse_apps.os.getuid', return_value=os.getuid() + 1):
            with self.assertRaises(ValueError):
                self.cleaner.validate(result['scan_id'], [selected])
        body = json.loads(snapshot.read_text())
        body['created'] = int(time.time()) - 86401
        snapshot.write_text(json.dumps(body))
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [selected])

    def test_new_duplicate_installation_prevents_using_old_application_data_plan(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        result = self.cleaner.scan(app)
        self.app('Editor Copy', 'com.fixture.Editor')
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [self.by_path(result)[cache]['id']])
        bundle_only = self.cleaner.validate(result['scan_id'], [self.by_path(result)[app]['id']])
        self.assertEqual([item['path'] for item in bundle_only['items']], [str(app)])

    def test_engine_failure_does_not_fall_back_to_a_different_matching_algorithm(self):
        app = self.app()
        self.directory('com.fixture.Editor')
        with mock.patch.object(self.cleaner, '_discover', side_effect=RuntimeError('original engine unavailable')):
            with self.assertRaisesRegex(RuntimeError, 'original engine unavailable'):
                self.cleaner.scan(app)

    def test_codesign_entitlements_are_read_as_plist_and_fail_closed(self):
        app = self.app()
        payload = plistlib.dumps({'com.apple.security.application-groups': ['TEAM.fixture.app', 17]})
        # Exercise the real parser with a simulated signed-app response.
        parser = self.entitlement_parser
        with mock.patch('macpulse_apps.subprocess.run', return_value=subprocess.CompletedProcess([], 0, payload, b'')):
            self.assertEqual(parser(self.cleaner, self.cleaner._app(app)), ['TEAM.fixture.app'])
        with mock.patch('macpulse_apps.subprocess.run', side_effect=subprocess.TimeoutExpired('codesign', 4)):
            self.assertEqual(parser(self.cleaner, self.cleaner._app(app)), [])

    def test_existing_nested_file_changes_invalidate_directory_metadata_snapshot(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        nested = cache / 'nested'
        nested.mkdir()
        document = nested / 'synthetic-fixture.bin'
        document.write_bytes(b'initial fixture')
        result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        self.assertEqual(item['validation_scope'], 'complete')
        self.assertTrue(item['tree_fingerprint']['complete'])
        before = identity(cache)
        document.write_bytes(b'changed synthetic fixture after the scan')
        self.assertEqual(identity(cache), before, 'the target directory identity alone misses a descendant content change')
        with self.assertRaisesRegex(ValueError, '目录内容'):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_new_nested_descendants_invalidate_complete_directory_snapshot(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        nested = cache / 'nested'
        nested.mkdir()
        result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        before = identity(cache)
        (nested / 'new-fixture.bin').write_bytes(b'new synthetic child')
        self.assertEqual(identity(cache), before)
        with self.assertRaisesRegex(ValueError, '目录内容'):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_large_tree_snapshot_states_sampled_scope_and_rechecks_the_same_prefix(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        for index in range(12):
            (cache / ('entry-%02d.bin' % index)).write_bytes(b'synthetic fixture')
        with mock.patch('macpulse_apps.TREE_MAX_NODES', 5), mock.patch('macpulse_apps.MIN_SAMPLED_NODES', 1):
            result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        self.assertTrue(item['size_partial'])
        self.assertEqual(item['validation_scope'], 'sampled')
        self.assertEqual(item['tree_fingerprint']['nodes'], 5)
        self.assertFalse(item['tree_fingerprint']['complete'])
        self.assertTrue(item['can_select'], 'large trees remain available for deliberate selection')
        self.assertFalse(item['default_selected'])
        self.assertTrue(any('仅校验' in evidence and '未覆盖' in evidence for evidence in item['evidence']))
        self.assertTrue(self.cleaner.validate(result['scan_id'], [item['id']])['ok'])
        (cache / 'entry-00.bin').write_bytes(b'changed synthetic file in the sampled prefix')
        with self.assertRaisesRegex(ValueError, '目录内容'):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_unreadable_descendant_marks_size_partial_and_disables_removal(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        blocked = cache / 'unreadable'
        blocked.mkdir()
        original_scandir = os.scandir
        def guarded_scandir(path):
            if Path(path) == blocked:
                raise PermissionError('synthetic unreadable fixture')
            return original_scandir(path)
        with mock.patch('macpulse_apps.os.scandir', side_effect=guarded_scandir):
            result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        self.assertTrue(item['size_partial'])
        self.assertFalse(item['tree_fingerprint']['enumeration_ok'])
        self.assertTrue(item['protected'])
        self.assertFalse(item['can_select'])
        self.assertFalse(item['default_selected'])
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_directory_entry_limit_marks_usage_partial(self):
        directory = self.directory('com.fixture.LargeCache')
        leaf = directory / 'content'
        # Simulate a huge directory without creating ten thousand fixture files.
        entries = [types.SimpleNamespace(name='entry-%05d' % i, path=str(leaf)) for i in range(10001)]
        self.cleaner.deadline = time.monotonic() + 20
        with mock.patch('macpulse_apps.os.scandir', return_value=contextlib.nullcontext(iter(entries))):
            _, partial, fingerprint = self.cleaner._usage(directory, metadata=True)
        self.assertTrue(partial)
        self.assertFalse(fingerprint['enumeration_ok'])
        self.assertTrue(any('项目过多' in warning for warning in self.cleaner.warnings))

    def test_framework_helper_protection_index_does_not_add_original_candidates(self):
        app = self.app()
        helper = app / 'Contents/Frameworks/Vendor/Worker.app'
        self.plist(helper / 'Contents/Info.plist', {'CFBundleIdentifier': 'net.frameworkvendor.Worker'})
        self.plist(helper / 'Contents/Helpers/Inner.xpc/Contents/Info.plist',
                   {'CFBundleIdentifier': 'net.frameworkvendor.InnerWorker'})
        first = self.directory('net.frameworkvendor.Worker')
        inner = self.directory('net.frameworkvendor.InnerWorker')
        result = self.cleaner.scan(app)
        self.assertTrue(self.cleaner.identifiers_complete)
        related = self.by_path(result)
        self.assertNotIn(first, related)
        self.assertNotIn(inner, related)
        ids = self.cleaner._installed_identifiers([self.cleaner._app(app)])
        self.assertTrue({'net.frameworkvendor.worker', 'net.frameworkvendor.innerworker'} <= ids)

    def test_shared_framework_helper_identity_protects_associated_cache(self):
        first = self.app('First', 'com.firstvendor.First')
        second = self.app('Second', 'com.secondvendor.Second')
        for app in (first, second):
            self.plist(app / 'Contents/Frameworks/SharedHelper.app/Contents/Info.plist',
                       {'CFBundleIdentifier': 'net.sharedframework.Worker'})
        cache = self.directory('net.sharedframework.Worker')
        with mock.patch.object(ApplicationCleaner, '_entitlements', return_value=['net.sharedframework.Worker']):
            item = self.by_path(self.cleaner.scan(first))[cache]
        self.assertTrue(item['shared'])
        self.assertFalse(item['can_select'])

    def test_linked_code_bundles_are_not_followed_or_associated_with_application(self):
        app = self.app()
        external = self.root / 'Outside.app'
        self.plist(external / 'Contents/Info.plist', {'CFBundleIdentifier': 'net.external.Linked'})
        link = app / 'Contents/Helpers/Linked.app'
        link.parent.mkdir(parents=True)
        link.symlink_to(external, target_is_directory=True)
        cache = self.directory('net.external.Linked')
        result = self.cleaner.scan(app)
        self.assertFalse(self.cleaner.identifiers_complete)
        self.assertNotIn('net.external.linked', self.cleaner._installed_identifiers([self.cleaner._app(app)]))
        self.assertNotIn(cache, self.by_path(result))

    def test_bounded_embedded_index_retains_app_but_protects_uncertain_associations(self):
        app = self.app()
        self.plist(app / 'Contents/Frameworks/Helper.app/Contents/Info.plist',
                   {'CFBundleIdentifier': 'net.frameworkvendor.Worker'})
        cache = self.directory('com.fixture.Editor')
        with mock.patch('macpulse_apps.EMBEDDED_MAX_DIRECTORIES', 1):
            result = self.cleaner.scan(app)
        items = self.by_path(result)
        self.assertFalse(self.cleaner.identifiers_complete)
        self.assertTrue(items[app]['can_select'])
        self.assertTrue(items[cache]['shared'])
        self.assertFalse(items[cache]['can_select'])
        self.assertTrue(any('未能完整读取' in warning for warning in result['warnings']))

    def test_cleanup_plan_has_a_total_metadata_recheck_budget(self):
        app = self.app()
        cache = self.directory('com.fixture.Editor')
        result = self.cleaner.scan(app)
        selected = self.by_path(result)[cache]['id']
        with mock.patch('macpulse_apps.PLAN_RECHECK_SECONDS', 0):
            with self.assertRaisesRegex(ValueError, '时限'):
                self.cleaner.validate(result['scan_id'], [selected])

    def test_unrelated_broken_app_does_not_disable_verified_application_data_cleanup(self):
        app = self.app('Example', 'net.examplevendor.Example')
        (self.applications / 'BrokenOther.app').mkdir()
        cache = self.directory('net.examplevendor.Example')
        result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        self.assertFalse(self.cleaner.inventory_complete)
        self.assertTrue(item['can_select'])
        self.assertFalse(item['shared'])
        self.assertTrue(self.cleaner.validate(result['scan_id'], [item['id']])['ok'])

    def test_broken_target_helper_protects_its_related_data_without_blocking_other_apps(self):
        broken = self.app('BrokenHost', 'net.brokenvendor.Host')
        (broken / 'Contents/Helpers/BrokenWorker.app').mkdir(parents=True)
        example = self.app('Example', 'net.examplevendor.Example')
        broken_cache = self.directory('net.brokenvendor.Host')
        example_cache = self.directory('net.examplevendor.Example')
        result = self.cleaner.scan(broken)
        self.assertFalse(self.by_path(result)[broken_cache]['can_select'])
        fresh = self.new_cleaner()
        result = fresh.scan(example)
        item = self.by_path(result)[example_cache]
        self.assertFalse(fresh.identifiers_complete)
        self.assertTrue(item['can_select'])
        self.assertTrue(fresh.validate(result['scan_id'], [item['id']])['ok'])

    def test_linked_installed_app_identifiers_protect_shared_application_data(self):
        target = self.root / 'Outside.app'
        self.plist(target / 'Contents/Info.plist', {'CFBundleIdentifier': 'net.externalvendor.App'})
        linked = self.applications / 'Alias.app'
        linked.symlink_to(target, target_is_directory=True)
        cache = self.directory('net.externalvendor.App')
        app = self.app('Other', 'net.externalvendor.App')
        result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        self.assertTrue(item['shared'])
        self.assertFalse(item['can_select'])
        self.assertTrue(self.cleaner.inventory_complete)

    def test_framework_version_alias_and_resource_helper_are_indexed_without_following_alias(self):
        app = self.app()
        framework = app / 'Contents/Frameworks/Fixture.framework'
        version = framework / 'Versions/A'
        self.plist(version / 'Resources/Info.plist', {'CFBundleIdentifier': 'net.fixture.Framework'})
        self.plist(version / 'Resources/Worker.app/Contents/Info.plist', {'CFBundleIdentifier': 'net.fixture.ResourceWorker'})
        (framework / 'Versions/Current').symlink_to('A', target_is_directory=True)
        (framework / 'Resources').symlink_to('Versions/Current/Resources', target_is_directory=True)
        (framework / 'Worker.app').symlink_to('Versions/Current/Resources/Worker.app', target_is_directory=True)
        cache = self.directory('net.fixture.ResourceWorker')
        result = self.cleaner.scan(app)
        self.assertTrue(self.cleaner.identifiers_complete)
        self.assertNotIn(cache, self.by_path(result), 'the protection index cannot add candidates omitted by the original finder')
        self.assertIn('net.fixture.resourceworker', self.cleaner._installed_identifiers([self.cleaner._app(app)]))


    def test_removed_scan_modes_cannot_be_loaded_or_validated(self):
        app = self.app()
        result = self.cleaner.scan(app)
        selected = self.by_path(result)[app]['id']
        snapshot = self.cleaner.sessions / (result['scan_id'] + '.json')
        for mode in ('orphans', 'unknown', None):
            with self.subTest(mode=mode):
                body = dict(result, mode=mode)
                snapshot.write_text(json.dumps(body))
                with self.assertRaisesRegex(ValueError, '扫描类型已不再支持'):
                    self.cleaner.load(result['scan_id'])
                with self.assertRaisesRegex(ValueError, '扫描类型已不再支持'):
                    self.cleaner.validate(result['scan_id'], [selected])

    def test_old_python_snapshot_requires_a_new_original_engine_scan(self):
        app = self.app()
        result = self.cleaner.scan(app)
        snapshot = self.cleaner.sessions / (result['scan_id'] + '.json')
        body = dict(result)
        body.pop('engine')
        body.pop('engine_paths')
        snapshot.write_text(json.dumps(body))
        with self.assertRaisesRegex(ValueError, '规则已更新'):
            self.cleaner.validate(result['scan_id'], [result['items'][0]['id']])

    def test_disappearing_original_candidate_stays_visible_and_cannot_be_selected(self):
        app = self.app()
        cache = self.file('com.fixture.Editor.plist')
        original = self.cleaner._discover
        def remove_after_discovery(*args):
            result = original(*args)
            cache.unlink()
            return result
        with mock.patch.object(self.cleaner, '_discover', side_effect=remove_after_discovery):
            result = self.cleaner.scan(app)
        item = self.by_path(result)[cache]
        self.assertEqual(set(result['engine_paths']), {i['path'] for i in result['items']})
        self.assertEqual(item['validation_scope'], 'unavailable')
        self.assertFalse(item['can_select'])
        with self.assertRaises(ValueError):
            self.cleaner.validate(result['scan_id'], [item['id']])

    def test_wrapped_application_identity_protects_another_installations_shared_data(self):
        app = self.app()
        outer = self.applications / 'Wrapped.app'
        self.plist(outer / 'Contents/Info.plist', {'CFBundleName': 'Outer Wrapper'})
        inner = outer / 'Wrapper/Editor.app'
        self.plist(inner / 'Contents/Info.plist', {'CFBundleIdentifier': 'com.fixture.Editor', 'CFBundleName': 'Editor'})
        cache = self.directory('com.fixture.Editor')
        wrapper = self.cleaner._app(outer)
        self.assertEqual(wrapper['bundle_id'], 'com.fixture.Editor')
        self.assertEqual(wrapper['bundle_path'], str(inner))
        item = self.by_path(self.cleaner.scan(app))[cache]
        self.assertTrue(item['shared'])
        self.assertFalse(item['can_select'])

    def test_other_installed_application_remains_an_original_candidate_but_is_protected(self):
        app = self.app('Editor', 'com.acmevendor.Editor')
        other = self.app('AcmeVendor Manager', 'com.acmevendor.Manager')
        result = self.cleaner.scan(app, sensitivity='deep')
        item = self.by_path(result)[other]
        self.assertIn(str(other), result['engine_paths'])
        self.assertTrue(item['shared'])
        self.assertFalse(item['can_select'])
        self.assertFalse(item['default_selected'])

    def test_original_engine_timeout_is_returned_as_a_json_error(self):
        import io
        import macpulse as mp
        cleaner = mock.Mock()
        cleaner.scan.side_effect = subprocess.TimeoutExpired('pearcleaner-scan', 180)
        output = io.StringIO()
        with mock.patch.object(mp, 'application_cleaner', return_value=cleaner), \
                mock.patch.object(mp, 'read_stdin_json', return_value={'path': '/Applications/Fixture.app'}), \
                contextlib.redirect_stdout(output):
            status = mp.cmd_app(types.SimpleNamespace(action='apps-scan'))
        response = json.loads(output.getvalue())
        self.assertEqual(status, 1)
        self.assertFalse(response['ok'])
        self.assertIn('timed out', response['error'])


if __name__ == '__main__':
    unittest.main()
