# Storage cleanup interface

Scene: Operate. The user needs to identify an application, inspect related
files and choose a cleanup action without losing the current selection.

The visual direction follows macOS utility applications and the supplied
Pearcleaner reference: a quiet source list, native application icons, file rows
with thin separators, disclosure details and a persistent selection toolbar.

Palette: sidebar #F5F5F7, workspace #FFFFFF, primary text #1D1D1F and selection
#007AFF. Existing dark appearance tokens remain supported. Typography uses SF
Pro and PingFang through the existing Apple font stack, as explicitly requested
by the user's macOS visual direction. This takes precedence over the generic
UI skill's recommendation to avoid system fonts.

Spacing uses a 4px scale. The application source list is approximately 280px
wide and the file workspace fills the remaining width. At 800px and below,
the inner columns stack. Search, selection and async progress retain focus and
scroll position. Keyboard focus and disabled/protected states remain visible.

The storage cleanup section has three independent routes:

| Route | Function |
| --- | --- |
| `#/cleanup` | Tabs for cache cleanup and deleted files still held open |
| `#/applications` | Application removal |
| `#/large-files` | Large files |

The application page has its own state, file search, filters,
empty/loading/error views and action toolbar. The cache cleanup page switches
between the “缓存清理” and “已删除但仍占用” tabs, displaying one tab's content at a time.
The old cleanup-tab links map to the corresponding route; removed residue links return to cache cleanup; `#/open-files` opens
the deleted-file tab within cache cleanup. The shared time comparison control appears only on
pages where it changes the displayed data.

MacPulse has no payment, subscription, membership, trial, activation or paid
unlock mechanism. AI requests use the user's configured endpoint; external
providers set their own terms. Upstream source attribution and the complete
Pearcleaner license remain in the project and installed app.
