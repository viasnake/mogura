# Mogura UI QA

**[9e9073b](https://github.com/viasnake/mogura/commit/9e9073bdf85767999562a0e9c9cd112daaa05a5e) · [PR #9](https://github.com/viasnake/mogura/pull/9) · 2026-12-13 JST · version 0.02**

**One display bug remains.** The inventory can label a disabled disk as selectable. The server rejected the affected requests. Existing data, result browsing, file downloads and the disk removal checks passed.

These are screenshots of the installed application. A test client supplied synthetic inventory and results to the scanner API on loopback. The package names and finding IDs are examples. No real disk was attached. The screenshots use Japanese unless indicated. Mogura displays scan timestamps in UTC.

[Disk selection](#disk-selection) · [Results](#results) · [Disk removal](#disk-removal) · [Existing data](#existing-data) · [Mobile](#mobile) · [Test scope](#test-scope)

## Finding 1 — Disabled disk still says selectable

**Impact** — An operator can see 選択可 (selectable) on a disk with no usable option. This was reproducible after normal inventory expiry, when cleanup was pending and when a scanner reported a discovery error alongside previously selectable targets.

1. Open the scan page with an online scanner. Select `/dev/vdb1`.
2. Stop sending inventory. Wait for the 30-second expiry and the next five-second page refresh.
3. Observe the offline indicator. Both partitions are disabled and the previous selection is cleared. The header of `/dev/vdb` still says 選択可.
4. Submit the previously selected target directly to the server with the form's valid session. It returns HTTP 409. No new job appears.

![Expired inventory with both partitions disabled and the selectable label still visible](screens/20-stale.png)

[Close-up](screens/21-stale-disk.png) · [Discovery error](screens/18-incomplete.png) · [Pending cleanup](screens/19-blocked.png)

The [inventory template](../../lib/Mogura/Server/templates/inventory.html.ep) calculates the label from the per-target flag. Its radio buttons also consider scanner availability. [Server validation](../../lib/Mogura/Server/Store.pm) rejected all three cases.

**Suggested acceptance test** — For each attached disk, show 選択可 only when at least one partition can be selected. Recheck after expiry, a discovery failure, pending cleanup and a successful refresh. Preserve the separate live-root behavior.

## Disk selection

The system root and two partitions on a copy were available. The mounted archive disk was disabled. Selecting the ext4 partition, adding two tags and a note, then submitting the form queued the correct target.

![Scan page with ext4 selected, XFS available and the mounted volume disabled](screens/02-select.png)

[Complete form](screens/02-form.png) · [Phone layout](screens/03-phone-select.png)

After the test client claimed the job and reported a mounted filesystem, Mogura displayed the warning to keep the disk attached.

![Mounted scan with the do not disconnect warning](screens/04-running.png)

With incomplete discovery, Mogura required explicit selection of the live root. Pending cleanup disabled every candidate. The inconsistent disk label in both states is tracked above.

## Results

The server rejected a Syft document with a null row (HTTP 409). The rejected document was unavailable for download. Retrying valid data and repeating the same upload succeeded. Downloaded Syft, CycloneDX, Grype and log files matched the input bytes.

![Completed scan and package list with 24 fixture packages](screens/05-packages.png)

The two result tables kept independent filters. Searching for `High` matched three of the twelve findings. Sorting by ID placed QA-2026-0109 first. Searching the package table for `demo-web-console` left the three finding rows unchanged.

![High severity search results in descending ID order](screens/08-search.png)

[All 12 findings](screens/06-matches.png) · [Complete scan page](screens/07-completed.png) · [Scan metadata and download controls](screens/14-actions.png)

## Disk removal

**Online** — The scanner reported the original attachment as selectable after unmount. The page displayed 取り外し可能 (safe to disconnect).

![Online state with a draft note and positive removal indication](screens/09-online.png)

**Offline** — We cleared the last-seen timestamp in the disposable database. The open page withdrew the confirmation and warned against disconnecting. The unsaved note remained in the editor. Downloaded metadata still contained the saved version.

![The same page after loss of inventory, with the draft unchanged and removal warning restored](screens/10-offline.png)

A queued job on the sibling XFS partition also blocked confirmation until cancellation. With JavaScript disabled, the scan page kept the warning.

## Existing data

The [v0.02](https://github.com/viasnake/mogura/tree/v0.02) storage code created five synthetic records in SQLite. The merged server opened them, displayed the original Japanese note and tags, downloaded an existing SBOM and built a searchable package list from it. After a server restart, both the original note and the newly saved note and tag were present.

![History containing five legacy records and the new scan](screens/11-history.png)

The `debian` tag selected the same three records before and after switching languages.

[Original note and tags](screens/01-legacy.png) · [Filtered history in Japanese](screens/12-filter.png) · [Filtered history in English](screens/13-english.png)

## Mobile

The page fit the 390 CSS pixel viewport. The findings table had 960 pixels of content in a 322-pixel scroll area. At the far right the operator can read the fixed version but loses sight of the finding ID and package. A sticky identifier or a compact row detail view would keep those values together.

| Scan summary | Findings at the left edge | Same rows at the right edge |
|---|---|---|
| ![Phone scan summary](screens/15-phone-results.png) | ![Finding IDs and packages](screens/16-phone-matches.png) | ![Fixed versions after horizontal scrolling](screens/17-phone-right.png) |

## Test scope

| Check | Result |
|---|---|
| [Post-merge GitHub Actions](https://github.com/viasnake/mogura/actions/runs/49033479651) | All four jobs passed on Ubuntu 24.04, covering x86_64 and aarch64. |
| Local Perl matrix | 761 tests passed on each even-numbered series from 5.26 through 5.44 on x86_64. The earlier matrix enabled the Syft exclusion fixture. |
| Build used for these screenshots | Debian 13 x86_64, Perl 5.40.1, local archive built from the merge. The install ran 761 tests. The server ran outside the checkout. |
| Browser | Playwright 1.66.0, Chromium 160.0.8195.19, desktop 1280 × 900 and emulated phone 390 × 844. All 11 repository browser tests passed. The screenshots include full pages and section captures. |
| Remaining release coverage | The post-merge run did not repeat the isolated VM mount tests for all six filesystems. Scanner API fixtures cannot establish filesystem safety or real distribution coverage. |

This branch contains the review and its screenshots. It leaves application code and the distribution version unchanged.
