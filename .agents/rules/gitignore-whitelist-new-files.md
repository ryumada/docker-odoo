---
trigger: always_on
category: Safety
tokens: ~60
---

# PROTOCOL: WHITELIST NEW FILES IN IGNORED FOLDERS

**Objective:** Never leave a new file silently git-ignored. An ignored file is never committed, so it never reaches deployments that pull this repo.

**Why:** `scripts/save-secret-file.sh` was created without a `!scripts/save-secret-file.sh` line in `.gitignore`. It was never pushed, so `Update Deployment Tool` did not install it on servers and Deployment Control's Google Drive key push failed with a sudo error.

These folders are ignored by default (`<folder>/*`) and only work by whitelist (`!<folder>/<file>`):

- `scripts/`
- `utilities/`
- `conf/`
- `git/`
- `odoo-base/`
- `deployments/`
- `.secrets/` (only `*.example` and `README.md`; never whitelist a real secret)
- `.vscode/`

**When you create a file inside one of these folders:**

1. Add `!<folder>/<filename>` to `.gitignore`, in the folder's block, keeping its alphabetical order.
2. Verify it is no longer ignored. The command must print nothing and exit 1:
   ```bash
   git check-ignore <folder>/<filename>
   ```
   Do not add `-v`: with `-v` git also prints the matching `!` line and exits 0, so a whitelisted file looks ignored.
3. Confirm git sees it: `git status --short <folder>/<filename>` shows `??` or `A`.
4. For a new `scripts/` file that needs `sudo`, also register it in `scripts/installer/install_sudoers.sh` and in Deployment Control's `setup.sh` sudoers list.

A renamed file needs the same steps: update its `!` line to the new name.
