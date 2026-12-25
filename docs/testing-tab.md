# Testing tab

Per-package checks for a Munki repository, with a checklist the team can commit. Turn it on in **Settings → Testing**.

## What Validate does

1. Pkginfo schema check and script lint.
2. A `munkipkg` build, when a project with the package's name is in the projects folder set in Settings → Build.
3. Installer check: the file under `pkgs/` exists, is not empty and, for a `.pkg`, what `pkgutil --check-signature` says.
4. Only with **Install and uninstall on this Mac** turned on: install, `installs[]` check, uninstall.

**Validate all** runs steps 1 and 3 for every package, never installs, and writes a results file under `.munkistudio/testing-results/`.

## Installing on this Mac

This changes the Mac you are using. It is off by default, and each run shows what will be installed and removed before anything happens. **Check Without Installing** runs the other steps only.

macOS asks for an administrator password for the privileged steps.

| Pkginfo | Install | Uninstall |
|---|---|---|
| `.pkg` | `installer -pkg … -target /` | by `uninstall_method` |
| `.dmg` with `items_to_copy` | copies each item | by `uninstall_method` |
| `.dmg` without | its one inner package, or every top-level app into `/Applications` | by `uninstall_method` |

Uninstall methods: `uninstall_script`, `removepackages` (forgets the receipts; the files stay) and `remove_copied_items`. The uninstall runs only after a successful install, and also removes a copy that was on the Mac before the run.

The package's own install scripts run as usual for a `.pkg`. The pkginfo's `preinstall_script` and `postinstall_script` are not run: this calls `installer` directly, not Munki.

## Checklist

`.munkistudio/testing-checklist.json` is the stored form; `testing-checklist.md` is written beside it for review. **Export** writes both.
