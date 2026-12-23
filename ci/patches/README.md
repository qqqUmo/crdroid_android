# Local ROM patches

Drop `*.patch` files here (from `git format-patch` or `git diff`). `ci/build.sh`
applies them in filename order from the top of the synced source tree during
preparation, before the build starts:

- a patch that is already applied (reverse check passes) is skipped;
- a patch that no longer applies fails preparation immediately with the
  `git apply` error in the log;
- patches are isolated to this fork, so the crDroid/Lineage upstream sources
  stay untouched.

Note: `ci/build.sh` also edits product makefiles for `ci/remove_packages.txt`
and inserts a managed block into
`device/xiaomi/topaz/overlay/SettingsProviderTopaz/res/values/defaults.xml`;
avoid patching that exact overlay block.
