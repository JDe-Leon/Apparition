# Apparition, group build

This branch (`group`) is [Apparition](https://github.com/illixion/Apparition) 1.1.1 (MIT) with the
changes below, so it can be installed and kept running with no computer where iOS allows it.

| Change | Where |
|---|---|
| Mounts the Developer Disk Image before JIT, without asking (upstream asks before downloading it) | `core/src/ddi.rs`, `Probe/DeveloperDiskImage.swift` |
| Signs in through an anisette server by default (`https://mac-ani.jkcoxson.com`), changeable in Setup > Apple ID | `Probe/AccountModel.swift`, `Probe/UI/SetupView.swift` |
| Pairs with itself from Settings on iOS 27 and later | `core/src/selfpair.rs`, `Probe/SelfPairing.swift` |
| Imports pairing files from other tools: RemotePairing records, and lockdown pair records (iLoader, StikDebug, SideInstaller), which work up to iOS 26.3 | `Probe/PairingRecord.swift`, `core/src/tunnel.rs` |
| Takes over an app already installed (by another copy of Apparition, or another sideloader): Library > Other apps > Manage with Apparition, then its IPA. Updated in place, data kept | `Probe/LibraryModel.swift`, `Probe/UI/LibraryView.swift` |
| Copies one app's data to another on the device, with no computer: Tools > Copy App Data | `core/src/datacopy.rs`, `Probe/DataCopy.swift`, `Probe/UI/DataCopyView.swift` |
| Doesn't offer upstream's releases as updates (they'd replace these changes) | `Probe/SelfUpdate.swift` |
| Builds the IPA on GitHub Actions and publishes it at a fixed link | `.github/workflows/group-ipa.yml` |

## Install

The IPA: https://github.com/JDe-Leon/Apparition/releases/download/group-latest/Apparition-Group.ipa

**With SideInstaller (no computer on iOS 27+):** open
<https://sideinstaller.net/open.html?url=https%3A%2F%2Fgithub.com%2FJDe-Leon%2FApparition%2Freleases%2Fdownload%2Fgroup-latest%2FApparition-Group.ipa>
on the iPhone and let SideInstaller install it. Or any sideloader (Sideloadly, SideStore, AltStore).

Then, in Apparition:

1. **Connection:** install LocalDevVPN from the App Store, connect it, and choose Local VPN.
2. **Pairing:**
   - **iOS 27 and later:** Start Pairing, then Settings > Privacy & Security > Developer Mode >
     Pair with Apparition, and type the code Apparition shows.
   - **iOS 17.4 to 26.3:** Import Pairing File. SideInstaller's (Pairing > Export), StikDebug's,
     iLoader's or idevice_pair's works. A friend's iPhone can make one with SideInstaller's Side by
     Side, with no computer. Sharing the file to Apparition, or dropping it in Files > Apparition,
     works too.
   - **iOS 26.4 to 26.x:** the device refuses lockdown pairing files through LocalDevVPN, and can't
     pair with itself yet, so it needs a RemotePairing file from a computer (idevice_pair's Remote
     pairing, or the Apparition desktop app), or an update to iOS 27.
3. **Apple ID:** sign in, with Remember password on so refreshes run on their own. The anisette
   server is already set; change it under the sign-in form if it ever stops working.
4. **Certificate (error 7460):** a free Apple ID has two certificates, and the app that installed
   Apparition already uses one. Setup > Apple ID > Get SideStore's Certificate asks SideStore for
   its certificate (allow it there), or choose a .p12 exported from SideInstaller. Apparition
   then signs with that same certificate instead of asking for a new one.

Apparition then refreshes itself and the apps it installed, and Launch with JIT mounts the disk
image when a restart has unmounted it.

An app Apparition installed is remembered inside Apparition's own storage. A copy of Apparition
installed afresh (deleted first, or under another bundle ID by another sideloader) starts with an
empty library and lists those apps under Other apps; Manage with Apparition takes each back
without deleting it.

## Updating

Pushing to `group` rebuilds and replaces the `group-latest` release. Install the new IPA over the
old one with SideInstaller (or your sideloader); Apparition's data and pairing stay.

To bring in upstream changes: `git fetch origin && git merge origin/main`, then check the files in
the table above.

## Updating Apparition

Tap **Check for Update** on Apparition's card in the Library. It compares this copy's group
commit with the `group-latest` release on GitHub, downloads the IPA, re-signs it like a refresh
and installs it over this copy, keeping its apps, pairing and settings. The update applies when
Apparition next closes. Choosing Apparition's own IPA as an app to install is refused: it would
take the ID this copy holds. Copies built before this change can't update themselves: update those once with siboot,
SideInstaller or your sideloader, installing over the existing copy (never uninstall first: the
library and pairing live in it).

## Moving FF7EC's data to FF7EC Reunion

FF7EC Reunion is its own app and starts empty. With both installed:

1. Install FF7EC Reunion through Apparition, with the same Apple ID as the old game. Don't open it yet.
2. Check there is room: the copy needs as much free storage as the game's data, about 24 GB, plus 1 GB.
   With 40 GB or more free it starts copying at once; with less it reads everything first to check that it fits.
3. Tools > **Copy App Data**. Both games are chosen already. Pick what to copy: game data, game save, mod settings.
4. **Copy Data…** closes both games and starts. Keep Apparition open and LocalDevVPN connected until it's done.
5. Open FF7EC Reunion and check the account before deleting the old game.

If it's stopped or interrupted, start it again: files that arrived aren't copied twice. The old game isn't
changed. The account is in the Keychain, which isn't copied; it has carried over when both apps were
signed with the same Apple ID, so make sure the account can be recovered first.

## Refreshing away from Wi-Fi (Install Signed Copy)

On mobile data alone, LocalDevVPN's loop may not reach the device, so a refresh can sign but not
install. Apparition then keeps the signed copy and the app's card shows **Install Signed Copy**:

1. On mobile data, tap **Refresh** on the app. It signs (that needs internet) and, when the
   install can't get through, says the signed copy is kept.
2. Turn on **Airplane Mode**, check LocalDevVPN is connected, and tap **Install Signed Copy**.
   No internet is needed for this step.
3. Turn Airplane Mode off.

The copy is valid until its profile expires; refreshing again replaces it. Apparition's own
refresh works the same way, from Apparition's card. Not for apps with a watch app. A new app's first install still needs the
device reachable (its review lists the device's apps).

## JIT logs

Every JIT session Apparition serves writes a log file as it runs:
Files > On My iPhone > Apparition > JIT Logs, one file per session, named by date and app.
It fills in while the session is still going, so a game stuck on its loading screen already
has its log there; the last line (`end: …`) appears once the session ends, with the totals
(bytes prepared, faults and signals passed back to the app). The newest 20 are kept.

To send one: long-press the file in Files > Share. No need to keep Apparition open for it.
Frida Gadget (17.x) on iOS 26+ with TXM asks the debugger to "bless" its new code pages
(`brk #1337`, a page plan). Apparition answers it: the log shows `Frida page plan: blessed …`.
Before this, that request went unanswered and the app hung or crashed loading the gadget.

A loop of faults or signals is logged at its first few, then at the 100th, 1000th, and so on,
each with its time, which shows how fast it runs.

## Building (maintainers)

Every push to `group` builds on several macOS runners at once, and the first runner to finish publishes the
IPA to `group-latest` straight away; it never waits for the other runners. The owner wants it kept that way;
the full rules are in CLAUDE.md.
