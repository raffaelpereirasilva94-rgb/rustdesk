# RustDesk msi project

Use Visual Studio 2022 to compile this project.

This project is mainly derived from <https://github.com/MediaPortal/MediaPortal-2.git> .

## Steps

1. `python preprocess.py`, see `python preprocess.py -h` for help.
2. Build the .sln solution.

Run `msiexec /i package.msi /l*v install.log` to record the log.

## Usage

1. Put the custom dialog bitmaps in "Resources" directory. The supported bitmaps are `['WixUIBannerBmp', 'WixUIDialogBmp', 'WixUIExclamationIco', 'WixUIInfoIco', 'WixUINewIco', 'WixUIUpIco']`.

## Knowledge

### properties

[wix-toolset-set-custom-action-run-only-on-uninstall](https://www.advancedinstaller.com/versus/wix-toolset/wix-toolset-set-custom-action-run-only-on-uninstall.html)

| Property Name | Install | Uninstall | Change | Repair | Upgrade |
| ------ | ------ | ------ | ------ | ------ | ------ |
| Installed | False | True | True | True | True |
| REINSTALL | False | False | False | True | False |
| UPGRADINGPRODUCTCODE | False | False | False | False | True |
| REMOVE | False | True | False | False | True |

## TODOs

1. Start menu. Uninstall
1. custom options
1. Custom client.
    1. firewall and tcp allow. Outgoing
    1. Show license ?
    1. Do create service. Outgoing.

## Refs

1. [windows-installer-portal](https://learn.microsoft.com/en-us/windows/win32/Msi/windows-installer-portal)
1. [wxs](https://wixtoolset.org/docs/schema/wxs/)
1. [wxs github](https://github.com/wixtoolset/wix)

## MRDesk cooperative MSI: warning audit (V0.4.0 baseline)

The diagnostic reproduction of the approved V0.4.0 package produced 42
warnings and zero build errors (31 MSVC warnings and 11 ICE warnings).
The isolated correction branch targets the MSVC conversions and the
ICE61/ICE84 upgrade and validation policy. It does not alter the approved
V0.4.0 artifacts or authorize distribution.

Nine ICE60 warnings were mapped from the diagnostic MSI File table:
`peer_searchbar.ttf`, `MaterialIcons-Regular.otf`, `address_book.ttf`,
`gestures.ttf`, `Inter-Italic-Variable.ttf`, `tabbar.ttf`,
`device_group.ttf`, `more.ttf`, and `Inter-Variable.ttf`.
They are private Flutter application font assets, with version information
and an empty MSI Language column. They must remain private assets; do not add
Font table registration, invent language metadata or suppress ICE60. The
known warnings are accepted for this baseline pending repair/functional
validation, not a blanket acceptance of other ICE60 warnings.

The cooperative workspace now authors an exclusive older-version removal
range, retains newer-version/downgrade detection, and detects a different
product of the same MSI version without removing it. The launch condition
blocks that installation but permits maintenance of the registered product.
InstallValidate is unconditional; the existing afterInstallInitialize
upgrade schedule, native service rows, and cooperative process/session
handling are retained. The ordinary WiX package template is unchanged.

The read-only payload verifier checks the resulting MSI upgrade table,
secure detection properties, launch condition, and relevant execute
sequence. A new diagnostic build and VM tests (including maintenance,
same-version rejection, downgrade rejection, upgrade, uninstall, rollback
and functional connectivity) are required before release. An older cached
MSI retains its original policy; this correction is not retroactive.
