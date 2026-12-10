"""Keep MacPulse's code identity stable across local builds.

The private key lives in the user's keychain. A one-time, explicit setup can
trust this certificate for code signing only. TCC and system protection settings
are never edited.
"""
from __future__ import annotations

import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import tempfile


IDENTIFIER = "local.macpulse.agent"
CERTIFICATE_NAME = "MacPulse Local Updates"


def config_path():
    base = os.environ.get("MACPULSE_DIR") or str(Path.home() / "Library/Application Support/MacPulse")
    return Path(base).expanduser().resolve() / "signing.json"


def _run(args, *, check=True):
    result = subprocess.run([str(value) for value in args], capture_output=True, text=True)
    if check and result.returncode:
        detail = (result.stderr or result.stdout or "系统命令执行失败").strip()[-700:]
        raise RuntimeError("MacPulse 签名失败：" + detail)
    return result


def _load():
    path = config_path()
    if path.is_symlink():
        raise RuntimeError("签名配置不能是符号链接。")
    if not path.exists():
        return None
    try:
        config = json.loads(path.read_text())
        if config.get("schema") != 1 or not re.fullmatch(r"[a-fA-F0-9]{40}", config.get("identity", "")):
            raise ValueError("签名身份无效")
        if config.get("identifier") != IDENTIFIER or not isinstance(config.get("keychain"), str):
            raise ValueError("签名配置无效")
        return config
    except (OSError, ValueError, TypeError, AttributeError) as error:
        raise RuntimeError("无法读取固定签名配置；为保护已有授权，不会自动更换证书。") from error


def _available(identity, keychain=None, *, valid_only=False):
    command = ["/usr/bin/security", "find-identity", "-p", "codesigning"]
    if valid_only:
        command.append("-v")
    if keychain:
        command.append(keychain)
    result = _run(command, check=False)
    return bool(re.search(r"\b" + re.escape(identity) + r"\b", result.stdout, re.I))


def _trust_for_signing(config):
    if not config.get("certificate"):
        raise RuntimeError("固定签名配置缺少原证书，不能自动修改信任；请在钥匙串访问中检查原证书。")
    try:
        der = base64.b64decode(config["certificate"], validate=True)
    except (ValueError, TypeError) as error:
        raise RuntimeError("固定签名证书数据无效，未修改信任设置。") from error
    if hashlib.sha1(der).hexdigest().upper() != config["identity"].upper():
        raise RuntimeError("固定签名证书指纹不一致，未修改信任设置。")
    with tempfile.TemporaryDirectory(prefix="macpulse-trust-") as folder:
        certificate = Path(folder) / "certificate.der"
        certificate.write_bytes(der)
        # User domain only; no -d/admin trust, SSL, or general-purpose root trust.
        # macOS can ask the user to authorize this one-time policy change.
        _run(["/usr/bin/security", "add-trusted-cert", "-r", "trustRoot", "-p", "codeSign",
              "-k", config["keychain"], certificate])


def _ready(config, allow_trust, *, probe=False):
    if not _available(config["identity"], config["keychain"]):
        raise RuntimeError("固定签名证书或私钥不可用。请解锁原钥匙串或恢复原证书；不会自动生成新身份。")
    if not _available(config["identity"], config["keychain"], valid_only=True):
        if not allow_trust:
            raise RuntimeError("固定签名证书需要一次代码签名信任确认。请运行 python3 macpulse.py signing setup --trust；不会回退到临时签名。")
        _trust_for_signing(config)
        if not _available(config["identity"], config["keychain"], valid_only=True):
            raise RuntimeError("代码签名信任尚未生效，已保留原应用。请完成 macOS 的证书确认后重试。")
    if probe:
        with tempfile.TemporaryDirectory(prefix="macpulse-signing-probe-") as directory:
            target = Path(directory) / "probe"
            shutil.copyfile("/usr/bin/true", target)
            _sign(target, {"identity": config["identity"], "keychain": config["keychain"],
                           "requirement": _requirement(config["identity"])})
        config["ready"] = True
        _save(config)
    elif not config.get("ready"):
        raise RuntimeError("固定签名尚未完成验证。请运行 python3 macpulse.py signing setup 完成设置；未修改现有应用。")


def _existing_identity(app):
    if not app or not Path(app).exists():
        return None
    result = _run(["/usr/bin/codesign", "--display", "--verbose=4", "-r-", app], check=False)
    detail = result.stdout + result.stderr
    if result.returncode:
        raise RuntimeError("已有 MacPulse 的签名无法读取；为保留授权，已停止替换应用。")
    if "Signature=adhoc" in detail:
        return None
    requirement = re.search(r"(?m)^#?\s*designated => (.+)$", detail)
    if not requirement:
        raise RuntimeError("无法读取已有应用的身份要求；已停止更新。")
    # Our explicit DR already contains the exact certificate fingerprint. This
    # remains readable when a restricted diagnostic process cannot ask securityd
    # to decode the CMS certificate chain.
    pinned = re.search(r'\bcertificate\s+leaf\s*=\s*H"([a-fA-F0-9]{40})"', requirement.group(1))
    if pinned:
        return {"mode": "existing", "identity": pinned.group(1).upper(), "requirement": requirement.group(1)}
    with tempfile.TemporaryDirectory(prefix="macpulse-certificate-") as folder:
        prefix = str(Path(folder) / "certificate")
        _run(["/usr/bin/codesign", "--display", "--extract-certificates=" + prefix, app])
        leaf = Path(prefix + "0")
        if not leaf.is_file():
            raise RuntimeError("无法确定已有应用的签名证书；不会回退到临时签名。")
        identity = hashlib.sha1(leaf.read_bytes()).hexdigest().upper()
    return {"mode": "existing", "identity": identity, "requirement": requirement.group(1)}


def _requirement(identity):
    # Pin the actual signing certificate, not just the bundle identifier. Another
    # locally generated certificate cannot impersonate this installation.
    return f'identifier "{IDENTIFIER}" and certificate leaf = H"{identity}"'


def signing_fingerprint(existing_app=None):
    config = _load()
    if config:
        return {"mode": "local", "identity": config["identity"].upper(),
                "keychain": config["keychain"], "requirement": _requirement(config["identity"].upper())}
    return _existing_identity(existing_app) or {"mode": "unconfigured"}


def _save(config):
    path = config_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.is_symlink():
        raise RuntimeError("签名配置不能是符号链接。")
    fd, temporary = tempfile.mkstemp(prefix=".signing-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as output:
            json.dump(config, output, ensure_ascii=False, indent=2)
            output.write("\n")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def prepare_signing(existing_app=None, *, allow_create=False, allow_trust=False):
    directory = config_path().parent
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor = os.open(directory / "signing.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _prepare_signing(existing_app, allow_create=allow_create, allow_trust=allow_trust)


def _prepare_signing(existing_app=None, *, allow_create=False, allow_trust=False):
    config = _load()
    if config:
        existing = _existing_identity(existing_app)
        if existing and existing["identity"].upper() != config["identity"].upper():
            raise RuntimeError("固定签名配置与已安装应用的证书不一致；为保留已有磁盘授权，已停止更新。")
        _ready(config, allow_trust, probe=allow_create)
        return signing_fingerprint(existing_app)
    existing = _existing_identity(existing_app)
    if existing:
        if not _available(existing["identity"], valid_only=True):
            raise RuntimeError("找不到已有应用的签名私钥；为保留磁盘授权，已停止更新。")
        return existing

    if not allow_create:
        raise RuntimeError("尚未设置固定更新签名。请先运行 python3 macpulse.py signing setup --trust 完成一次设置；未修改现有应用。")

    keychain = _run(["/usr/bin/security", "default-keychain", "-d", "user"]).stdout.strip().strip('"')
    if not keychain:
        raise RuntimeError("没有可用的用户钥匙串，无法保存固定签名身份。")
    # Reuse an orphaned import if a previous setup was interrupted before saving
    # its public configuration. Never silently create a second signing identity.
    identities = _run(["/usr/bin/security", "find-identity", "-p", "codesigning", keychain]).stdout
    matching = set(re.findall(r'([A-Fa-f0-9]{40})\s+"' + re.escape(CERTIFICATE_NAME) + r'"', identities))
    if len(matching) > 1:
        raise RuntimeError("钥匙串中有多个 MacPulse 更新证书，请先保留原有证书；不会自动选择或更换。")
    if matching:
        identity = matching.pop().upper()
        pem = _run(["/usr/bin/security", "find-certificate", "-a", "-p", "-c", CERTIFICATE_NAME, keychain]).stdout
        certificates = re.findall(r"-----BEGIN CERTIFICATE-----\s*(.*?)\s*-----END CERTIFICATE-----", pem, re.S)
        candidates = [base64.b64decode(value) for value in certificates]
        certificate = next((value for value in candidates if hashlib.sha1(value).hexdigest().upper() == identity), None)
        if certificate is None:
            raise RuntimeError("找不到原更新证书，未新建或更换签名身份。")
    else:
        with tempfile.TemporaryDirectory(prefix="macpulse-signing-") as folder:
            folder = Path(folder)
            settings = folder / "openssl.cnf"
            settings.write_text("""[req]
distinguished_name = subject
x509_extensions = codesign
prompt = no
[subject]
CN = MacPulse Local Updates
[codesign]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
""")
            key, cert, package, password_file = [folder / name for name in ("key.pem", "cert.pem", "identity.p12", "password")]
            password = secrets.token_urlsafe(32)
            password_file.write_text(password)
            os.chmod(password_file, 0o600)
            _run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:3072", "-sha256", "-nodes",
                  "-days", "36500", "-config", settings, "-keyout", key, "-out", cert])
            os.chmod(key, 0o600)
            der = folder / "cert.der"
            _run(["/usr/bin/openssl", "x509", "-in", cert, "-outform", "DER", "-out", der])
            identity = hashlib.sha1(der.read_bytes()).hexdigest().upper()
            certificate = der.read_bytes()
            _run(["/usr/bin/openssl", "pkcs12", "-export", "-inkey", key, "-in", cert,
                  "-name", CERTIFICATE_NAME, "-passout", "file:" + str(password_file), "-out", package])
            # Only codesign may use the imported private key without a separate
            # application access prompt. Do not use security import -A.
            _run(["/usr/bin/security", "import", package, "-k", keychain, "-P", password,
                  "-x", "-T", "/usr/bin/codesign"])
    if not _available(identity, keychain):
        raise RuntimeError("证书导入后不可用；未替换应用，也未更改任何磁盘权限。")
    config = {"schema": 1, "identifier": IDENTIFIER, "identity": identity, "keychain": keychain, "ready": False,
              "certificate": base64.b64encode(certificate).decode("ascii")}
    _save(config)
    _ready(config, allow_trust, probe=True)
    return signing_fingerprint(existing_app)


def _sign(app_path, signing):
    from macpulse import sign_widget_extension
    sign_widget_extension(app_path, signing["identity"], signing.get("keychain"))
    command = ["/usr/bin/codesign", "--force", "--sign", signing["identity"],
               "--identifier", IDENTIFIER, "--timestamp=none", "--requirements",
               "=designated => " + signing["requirement"]]
    if signing.get("keychain"):
        command += ["--keychain", signing["keychain"]]
    entitlements = os.path.join(app_path, "Contents/Resources/MacPulseWidgetHost.entitlements")
    if os.path.isfile(entitlements):
        command += ["--entitlements", entitlements]
    _run(command + [app_path])
    _run(["/usr/bin/codesign", "--verify", "--strict", "--test-requirement", "=" + signing["requirement"], app_path])


def sign_app(app_path, existing_app=None):
    signing = signing_fingerprint(existing_app)
    if signing["mode"] == "unconfigured":
        raise RuntimeError("请先运行 macpulse signing setup 建立固定更新签名。")
    if not _available(signing["identity"], signing.get("keychain"), valid_only=True):
        raise RuntimeError("固定签名身份不可用；已保留原应用，不会回退到临时签名。")
    _sign(app_path, signing)


def status(existing_app=None):
    result = signing_fingerprint(existing_app)
    config = _load()
    result["available"] = result["mode"] != "unconfigured" and (not config or config.get("ready", False)) and _available(result["identity"], result.get("keychain"), valid_only=True)
    if config:
        existing = _existing_identity(existing_app)
        if existing and existing["identity"].upper() != config["identity"].upper():
            result["available"] = False
            result["error"] = "固定签名配置与已安装应用的证书不一致，更新会停止以保留原授权。"
    return result
