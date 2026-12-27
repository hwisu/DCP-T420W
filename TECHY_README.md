# Brother DCP-T420W — technical guide

[Simple guide](README.md) · [한국어 기술 안내](TECHY_README.KO.md) · [Firmware pitfalls](PITFALLS.md)

Printing and scanning for the Brother DCP-T420W on modern macOS (originally
built and tested on macOS 26.5, Apple Silicon). The print side is a real CUPS driver —
filter plus PPD — giving the printer a proper queue with full paper, quality
and colour options. The scan side is a dependency-free eSCL client.

This project's print and command-line scan paths do not need Brother's software,
SANE, or an ICA plugin. The optional Image Capture route uses Brother's separate
ICA driver.

**If you are here because something is behaving strangely, read
[PITFALLS.md](PITFALLS.md) first** — it documents the firmware quirks this
driver works around, including the big one: *the scanner ignores every scan
setting you send it*.

## macOS compatibility

The binaries target macOS 11.0 and later and include both Apple Silicon and
Intel architectures. The deployment target is not a claim that every macOS
release has been tested.

| macOS | Driver version | Verification |
|---|---|---|
| macOS 26.5, Apple Silicon | Original development environment | Built and tested during development |
| Golden Gate 27.0.1 (26A434) | **1.3.4** | User reported that the release works fine |
| Tahoe 26.7.1 (25G241) | **1.3.4** | User reported that the release works fine |

The two v1.3.4 reports are community compatibility confirmations, not a full
feature-by-feature test matrix. They do not establish compatibility of
Brother's separate ICA scanner driver.

## Changes in 1.5.2

- The print filter now maps standalone IPP paper types such as
  `media-type=photographic-glossy` to their PPD choices. An explicit
  `MediaType` takes precedence when both are present.
- `brscan --status` exits with code 1 on connection errors, HTTP failures
  or missing state information. A normal scan can still proceed if the
  preliminary status query fails.
- Each page is fetched without using the URL cache and written atomically.
  When a scanner sends a PDF, `brscan` checks that its first page opens and
  rejects PDF data for image output. Use `--raw` to save the exact response.
- `make check` checks the local build and both PPD filter routes without
  requiring an installed driver. The package build reads the default version
  from the PPD and checks both architectures in all three executables.

## Changes in 1.5.0

- Use `APAirPrint: True` to select macOS' native colour switch and **Media &
  Quality** controls. This is a UI hint for the local driver, not a claim that
  the physical printer understands AirPrint. Keep both raster conversion edges;
  do not replace the PPD automatically or bypass the filter. Sharing remains separate.
- Supply eight localized `APPrinterPreset` entries with raster DPI in their names:
  six colour/grayscale document quality combinations on plain paper, and two
  high-quality colour photo presets for glossy and BP71 paper.
- macOS owns its Draft/Normal/Best labels and section disclosure state. The
  driver cannot force all sections open or rename those built-in quality labels.
- Advertise all three qualities to IPP clients. On this Mac, the previous
  `cupsPrintQuality` UI alone advertised only Normal via CUPS.
- Correct the BP71 choice to `com.brother-bp71`. The previous `Com.brotherBp71`
  became `com.brother-bp-71` in macOS CUPS. Re-save old BP71 user presets or use
  the new built-in BP71 preset. The filter also accepts the old CLI spelling.

Verified in TextEdit's actual print dialog, plus a job submitted to a stopped
loopback-only test queue and then cancelled. The PDF pipeline tests check actual
raster DPI, colour space and media type for every built-in preset. Physical
printing with this version remains separate from those checks.

## Changes in 1.4.0

**Behavior change: reverse page order is now the default.** The PPD declares
`DefaultOutputOrder: Reverse`, so macOS renders the last page first. This also
changes the automatic order of existing queues after a package upgrade. Jobs
or saved presets that explicitly request normal order still override the default.

To retain the previous behavior, choose **Paper Handling → Sheet Order → Normal**
in the print dialog and save that as a preset. For a single command-line job:

```sh
lp -d Brother_DCP_T420W -o outputorder=normal document.pdf
```

For the current user's command-line default, use
`lpoptions -p Brother_DCP_T420W -o outputorder=normal`; remove that override with
`lpoptions -p Brother_DCP_T420W -r outputorder`. App-specific saved settings may
still take precedence. Reverse ordering belongs to the PDF renderer, not the
streaming raster filter: incoming PWG/URF pages that are already rasterized are
not buffered and reversed again.

Other changes in 1.4.0:

- Group printer features as colour, quality, then paper type, with clearer
  English and Korean labels. macOS still owns the surrounding print dialog.
- Document native macOS presets for colour documents, grayscale documents and
  ink-saving drafts. These are user-created shortcuts, not presets installed
  automatically by the package.
- Explain the optional Brother ICA + Image Capture route. No new scanner GUI
  or ICA driver is included; `brscan` remains available independently.
- Split the everyday guides (`README.md`, `README.KO.md`) from the technical
  guides (`TECHY_README.md`, `TECHY_README.KO.md`).
- Record the user-reported v1.3.4 compatibility confirmations above. Do not
  relabel them as v1.4.0 hardware tests.

The print-order regression checks inspect the actual page pixels after Apple's
renderer and our filter: default reverse, explicit normal/reverse, and odd/even
selection are covered on the CUPS-raster and PWG-raster paths. Full offline
regressions also cover scanner behavior. Hardware output and Brother ICA
compatibility need separate testing.

## Why this exists

The DCP-T420W is **Mopria 2.0 certified but not an AirPrint device**. Its IPP
attributes advertise

```
document-format-supported = application/octet-stream, image/pwg-raster,
                            application/vnd.brother-hbp
pwg-raster-document-type-supported = sgray_8, srgb_8
```

but there is **no `urf-supported` attribute**, and URF is what macOS looks for
before it will drive a printer as AirPrint. So the printer answers Bonjour,
shows up in the Add Printer dialog, and then macOS has no model to attach to
it. The printer's own language, HBP (`usb_CMD=HBP,PJL`), is undocumented.

The way through is the format the printer already supports and that is fully
specified: **PWG Raster** (PWG 5102.4), over IPP.

## What it installs

| Component | Path | Role |
|---|---|---|
| `rastertobrother` | `/usr/libexec/cups/filter/` | CUPS raster → PWG Raster |
| `Brother DCP-T420W.ppd` | `/Library/Printers/PPDs/Contents/Resources/` | Option model |
| `brscan` | `/usr/local/bin/` | Scanner client |
| `brairprint` | `/usr/local/libexec/` | AirPrint Bonjour advertiser, for iOS |
| `com.hwisu.dcp-t420w.airprint.plist` | `/Library/LaunchDaemons/` | Keeps it resident — sharing option only |

The print path is

```
application/pdf → cgpdftoraster → application/vnd.cups-raster
                → rastertobrother → image/pwg-raster → ipp backend → printer
```

## Install

### The installer package

Download `DCP-T420W-<version>.pkg` from
[Releases](https://github.com/hwisu/DCP-T420W/releases) and open it. It installs
the filter, the PPD and `brscan`, then finds your printer over Bonjour and
creates a queue called `Brother_DCP_T420W`.

The installer shows one tick box, **Share the printer with iPhone, iPad and
other Macs**, off by default. See
[Printing from an iPhone or iPad](#printing-from-an-iphone-or-ipad) for what it
does and when you do not want it. Installing from the command line skips the
tick box, so there is a recipe for it in that section too.

The package is **not signed** — that needs a paid Apple Developer ID Installer
certificate. Gatekeeper will refuse a plain double-click, so either
**right-click the `.pkg` → Open**, or:

```sh
sudo installer -pkg DCP-T420W-1.5.2.pkg -target /
```

Everything inside is a universal binary (arm64 + x86_64) with no runtime
dependencies — no Python, no SANE, no background agents.

To build the package yourself:

```sh
./packaging/build-pkg.sh          # -> build/DCP-T420W-<version>.pkg
```

### From source instead

Build requirements are Xcode (or Command Line Tools) with a Swift 6 compiler
and the macOS SDK. There are no third-party packages, Python scripts, or
package-manager dependencies to update. CUPS, Bonjour, ImageIO,
and the other runtime frameworks are supplied and updated by macOS.

The builds select the macOS SDK and compiler through `xcrun`; see
[Swift's macOS toolchain guidance](https://www.swift.org/install/macos/).
Both universal and native builds target macOS 11.0. `SDK`, `MIN_OS`, `CC`,
`SWIFTC`, and compiler/linker flags can be overridden with `make` variables.
Swift's module cache defaults to `build/swift-module-cache` so builds do not
need to write to the user's global cache; override `MODULE_CACHE` if needed.
Use `make -B` after switching SDKs, compiler versions, or build flags.

```sh
make                                          # all three universal binaries
sudo ./install.sh                              # printing
sudo make -C scanner install                   # brscan -> /usr/local/bin
```

```sh
sudo ./install.sh --uri ipp://192.0.2.25:631/ipp/print   # skip discovery
sudo ./install.sh --name Office                          # queue name
sudo ./install.sh --no-queue                             # files only
sudo ./install.sh --share                                # share on the LAN
sudo ./uninstall.sh                                      # remove everything
```

Then:

```sh
lp -d Brother_DCP_T420W test/testpage-a4.pdf
```

### Removing it

```sh
sudo ./uninstall.sh
sudo rm -f /usr/local/bin/brscan
sudo pkgutil --forget com.hwisu.dcp-t420w
sudo pkgutil --forget com.hwisu.dcp-t420w.sharing
sudo cupsctl --no-share-printers    # only if you enabled sharing
```

## Printing from an iPhone or iPad

There is nothing to install on the phone, and nothing you *can* install: iOS has
no driver model at all. Its only print path is AirPrint, and this printer is
Mopria — no `urf-supported`, so no AirPrint. The phone has to print *through* a
Mac that already has this driver.

Ticking the installer's sharing box, or running `install.sh --share`, sets that
up. It takes three switches, and none of them implies the others:

| Switch | Effect |
|---|---|
| `cupsctl --share-printers` | cupsd moves from `Listen localhost:631` to `Port 631` plus `Allow @LOCAL` |
| `lpadmin -o printer-is-shared=true` | that one queue gets advertised |
| `brairprint`, as a LaunchDaemon | publishes the Bonjour record iOS is actually looking for |

The third one is not optional, and it is the part that is easy to miss. macOS
advertises a shared queue as plain `_ipp._tcp` with no `URF` key in its TXT
record; AirPrint clients browse the `_universal` subtype and ignore anything
without URF, so an iPhone reports **"No AirPrint Printers Found"** next to a
perfectly working shared printer. Declaring `*cupsUrfSupported` in the PPD does
not fix it either — the queue's own PPD copy carries the attribute and the TXT
record still comes out bare. PITFALLS.md §1.16 and §1.17 have the measurements.

So `brairprint` publishes a second record for the same queue with the subtype
and the TXT keys AirPrint wants. It proxies nothing: it registers a name, then
sleeps. Jobs land in the ordinary queue and take the ordinary path.

```
iPhone ──▶ ipp://your-mac:631/printers/Brother_DCP_T420W
             │
             ├─ application/pdf ─▶ cgpdftoraster ─┐
             │                                    ├─▶ rastertobrother ─▶ printer
             └─ image/urf ────────────────────────┘
```

Apple Raster arrives when iOS chooses URF over PDF, and needs no new code:
`cupsRasterOpen()` detects the `UNIRAST` sync word, so `rastertobrother` reads
both formats through the same calls. The PPD just has to declare the edge.

Installing from the command line has no tick box, so the choice has to be passed
in:

```sh
cat > /tmp/sharing.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><array><dict>
  <key>choiceIdentifier</key><string>com.hwisu.dcp-t420w.sharing</string>
  <key>choiceAttribute</key><string>selected</string>
  <key>attributeSetting</key><integer>1</integer>
</dict></array></plist>
EOF

sudo installer -pkg DCP-T420W-1.5.2.pkg \
     -applyChoiceChangesXML /tmp/sharing.plist -target /
```

To check what is actually on the air:

```sh
ippfind -T 6 _ipp._tcp.local. \
  -x echo "{service_name} URF=[{txt_URF}] rp=[{txt_rp}]" \;
```

```
Brother DCP-T420W                      URF=[] rp=[ipp/print]
Brother DCP-T420W @ your-mac           URF=[] rp=[printers/Brother_DCP_T420W]
Brother DCP-T420W (AirPrint)           URF=[CP1,IS1,PQ3-4-5,...,V1.4] rp=[printers/Brother_DCP_T420W]
```

The third line is the one the phone can see. If it is missing:
`sudo launchctl print system/com.hwisu.dcp-t420w.airprint`, and
`/var/log/brairprint.log`.

### What sharing opens up

Anyone on the same subnet can print **without a password** — that is how macOS
printer sharing works, and on a home network the worst case is wasted paper. Two
things are worth knowing:

* The setting follows the machine onto every network it joins. On a laptop that
  visits cafés or shared offices, leave it off, or stop the daemon and CUPS
  sharing when you are out.
* It is LAN only. Nothing reaches port 631 from outside unless your router
  forwards it.

Queue administration still needs authentication (`Require user @SYSTEM`), the
CUPS web interface stays off, and macOS does not ship `cups-browsed` — the
component behind the 2024 CUPS RCE chain. The Mac has to be awake.

To undo it without uninstalling the driver:

```sh
sudo launchctl bootout system/com.hwisu.dcp-t420w.airprint
sudo rm -f /Library/LaunchDaemons/com.hwisu.dcp-t420w.airprint.plist
sudo cupsctl --no-share-printers
```

### Scanning from a phone

Not possible through this route. eSCL scanning has no equivalent of AirPrint on
iOS, and `brscan` is a command-line tool for the Mac. Brother's **Mobile
Connect** app scans directly from the printer, and prints too, if you would
rather not keep a Mac awake.

## Supported options

* **Paper** — A4, Letter, Legal, Executive, A5, A6, Folio, Oficio, India Legal,
  4×6, 3.5×5 (L), 5×7, 5×8, #10, DL, C5 and Monarch envelopes, plus custom
  sizes from 88.9×127 mm to 215.9×355.6 mm.
* **Borderless** — A4, Letter, A6 and the four photo sizes carry `.Borderless`
  variants with zero margins. Constrained against plain paper, since full bleed
  is a photo-path feature.
* **Media type** — Plain, Inkjet, Glossy Photo, Brother BP71.
* **Quality** — Eco (300 dpi, saves ink), Standard Document and High Quality (600 dpi).
* **Colour** — Colour (`srgb_8`) or Grayscale (`sgray_8`).
* **Ink levels** — reported through IPP (`*cupsIPPSupplies`).

Margins come from the printer: 3 mm on cut sheet, 12 mm top and bottom on
envelopes, 0 for borderless.

### Finding the options in Preview

Open **File → Print**. Colour, copies, size (including borderless variants),
orientation and page range are on the main screen. Expand **Media & Quality**
for source, paper type and quality, **Layout** for pages per sheet, and **Paper
Handling** for collation, odd/even sheets, order and scaling. macOS also exposes
its Watermark section. An application's own print dialog may differ.

Top-level **Presets** includes eight driver-defined combinations with DPI in
their names. These ship with the PPD; users no longer have to create them first.
Document presets select plain paper; photo presets select the named photo media.
The native quality menu still says Draft/Normal/Best (300/600/600 raster dpi).
Normal and Best have the same resolution but send different IPP quality values.

Automatic sheet order retains the reverse default from 1.4.0. Reopen the printing
app after a PPD upgrade if it still shows the old interface. The layout and
whether expanded sections are remembered are controlled by macOS and the app.
Review page range, copies, orientation, size and order when switching presets.

Do not add a second odd/even option to the PPD: Preview already passes its
selection to CUPS as `page-set=odd` or `page-set=even`, and `cgpdftoraster`
applies it before the raster reaches this driver. A duplicate driver-side
filter would select the pages twice and can produce the wrong result.

## Why a custom filter, when `cgpdftoraster` can emit PWG Raster directly

It can, and CUPS would prefer that one-step route on cost. But its output
labels the page with **PPD names where PWG Raster calls for IPP keywords**:

| Field | `cgpdftoraster` direct | `rastertobrother` |
|---|---|---|
| `cupsPageSizeName` | `A4.Borderless` | `iso_a4_210x297mm` |
| `MediaType` | `Stationery` | `stationery` |
| `ImagingBoundingBox` | `[0 0 595 841]` | `[0 0 0 0]` (per spec) |

`iso_a4_210x297mm` and `stationery` are exactly the strings this printer
publishes in `media-supported` and `media-type-supported`. The direct path also
announces plain A4 as `A4.Borderless`, which is the wrong thing to tell an
inkjet about a plain-paper page.

The PPD declares two `*cupsFilter2` edges, both ending at `rastertobrother`:
one from `application/vnd.cups-raster`, and one from `image/urf` for AirPrint.
The PDF route uses the CUPS-raster edge, with `cgpdftoraster` feeding it.
Adding an edge for the `cgpdftoraster` stage itself backfires — CUPS treats it
as another route to `printer/<queue>`, so the custom final filter is skipped.

The filter also pads the rendered band out to full bleed if it ever arrives
inset, converts sRGB to grey when a colour raster reaches a monochrome job, and
maps PPD media choices to IPP keywords.

## Why these languages

Three languages, each doing the job it is actually best at.

**The print filter is C.** This is not really a free choice. A CUPS filter is a
process `cupsd` runs with the raster on stdin, and the raster API
(`cupsRasterReadHeader2`, `cupsRasterWritePixels`) is a C library shipped with
the OS. Writing it in C means linking `libcups` directly and getting the tested
PWG encoder for free. It also has to be quick: one A4 page at 600 dpi is a
**104 MB** raster, and this filter touches every row of it.

CUPS will happily execute a filter written in anything — Brother's own Linux
drivers use shell wrappers — but per-pixel work in an interpreter is orders of
magnitude slower, and you would have to reimplement PWG Raster encoding by hand.

*Rust* is the one genuinely credible alternative: same native binary, same
speed, and memory safety while parsing raster data derived from arbitrary PDFs,
which is the part of this code where a bug would be ugliest. The cost is FFI
bindings to `libcups` (or reimplementing PWG Raster, roughly 300 lines) plus a
toolchain anyone building from source has to install. Go works too, via cgo.
For ~370 lines against a C API, C stayed the pragmatic answer — but a Rust
rewrite would be a defensible change, not a step backwards.

**The scanner client is Swift.** eSCL is just HTTP and XML, so any language can
speak it, and the first version here was Python. Swift wins on macOS for one
reason: everything it needs is already in the OS. Bonjour discovery, URLSession,
XML parsing and — the big one — ImageIO/CoreGraphics for crop, rotate,
greyscale, thresholding and PDF output. That removes both the Python dependency
*and* the `sips` subprocesses the Python version shells out to.

The difference is measurable. Same scan, same options:

| | Python + sips | Swift + CoreGraphics |
|---|---|---|
| wall clock | 24.7 s | 12.0 s |
| lineart PDF | 276 KB | 77 KB |
| dependencies | `python3`, `sips` | none |

macOS does ship `/usr/bin/python3`, but on a machine without Command Line
Tools it is a stub that prompts to install them — not something an installer
should rely on.

The Python client has since been removed. It was never truly portable — it
depended on macOS's `sips` and `dns-sd` — and this project targets macOS only.

**Everything else is Swift or shell, and never ships.** `scripts/genppd.swift`
generates the PPD, `test/pwgdump.swift` and `test/pwg2png.swift` decode PWG Raster for
verification, `install.sh` and `packaging/build-pkg.sh` build and install. These
are development tools that run on your machine, not runtime dependencies of the
driver.

## Scanning

### Using the built-in Mac scanning UI

For a graphical scan workflow, try macOS **Image Capture** with Brother's
**Scanner Driver (ICA)** for the DCP-T420W. Brother documents this combination
in its [Image Capture instructions](https://support.brother.com/g/s/id/htmldoc/mfc/cv_dcp220/mexlte/html/GUID-6A4819EC-1724-4DEE-ABA5-BC35B08593A0_70.html).
Choose your installed macOS version on the model's
[official downloads page](https://support.brother.com/g/b/downloadtop.aspx?c=eu_ot&lang=en&prod=dcpt420w_all)
and check whether a matching ICA driver is available.

After installing that driver, open **Image Capture**, select the Brother under
**Devices** (USB) or **Shared** (network), and click **Show Details** to choose
the scan area, colour mode, output format and destination. Network discovery
requires the scanner to be reachable from the Mac.

This project's CUPS print driver and `brscan` do not install an ICA driver or
register a scanner in Image Capture. The native GUI route needs Brother's
separate driver; the command-line route below remains independent of it.

### Command-line scanning

`brscan` is a standalone eSCL (AirScan / Mopria Scan) client. The installer
package puts it in `/usr/local/bin`; from source it is:

```sh
make -C scanner && sudo make -C scanner install
```

It is a native universal binary with no runtime dependencies.

```sh
brscan                                   # full platen, colour, PDF
brscan --mode gray --out receipt.pdf
brscan --mode lineart --rotate 180 --out doc.pdf
brscan --crop a6 --out photo.jpg         # crop from the top-left of the glass
brscan --raw --out exactly-what-it-sent.jpg
brscan --status                          # query state without starting a scan
brscan --caps                            # what the scanner claims
brscan --list                            # find scanners on the network
```

### The firmware ignores scan settings

This is worth stating plainly, because it shapes the whole tool. The
DCP-T420W accepts a scan job and then **disregards the request body**. It
returns `201 Created` even for a body of `this is not xml at all`, and always
scans the same way: full platen, colour, JPEG, fixed size. Ask for
`Grayscale8` and you get three-channel colour; ask for `application/pdf` and
you get JPEG.

So `brscan` sends a correct, well-formed request anyway — harmless, and
sibling models may honour it — and then applies whatever the device ignored
locally using CoreGraphics and ImageIO. `--raw`
skips all of that and saves the scanner's bytes untouched.

| Option | Where it happens |
|---|---|
| `--mode gray` / `--mode lineart` | locally |
| `--crop`, `--rotate` | locally |
| `--format pdf/jpeg/png` | locally |
| `--dpi`, `--intent` | requested, then ignored by the device |

Scans come back 1680 × 2195 px covering the whole platen. The pixels are not
square — roughly 198 dpi across and 188 dpi down — so `--crop` scales each
axis separately. See [PITFALLS.md §2.3](PITFALLS.md).

PDFs generated from these images use the physical dimensions inferred from
the reported platen size, with cropping rounded to source pixels and width
and height swapped for 90°/270° rotation. `brscan` preserves these dimensions
even after grayscale or lineart conversion. The requested `--dpi` does not
determine PDF page size, since this firmware ignores it.

There is no document feeder: flatbed only, one page per scan, no duplex.

Invalid options are rejected before discovery or scanning. Crop dimensions
must be positive and finite, rotation must be 0/90/180/270, and the lineart
threshold must be 1–254. A failed page transfer reports an error and releases
the scanner job; it does not report a partially downloaded scan as successful.
Malformed capabilities, invalid platen dimensions, and failed capabilities
requests are rejected before creating a scan job. Multiple returned pages use
distinct names (`scan`, `scan-2`, or `scan.png`, `scan-2.png`).
The native client also handles Ctrl+C and SIGTERM during page transfers:
it cancels the pending request, attempts to release the scanner job, and exits
with status 130 or 143. Job deletion remains best-effort if the device is
unreachable or rejects cleanup.

## Layout

```
filter/rastertobrother.c   the print filter (C, links libcups)
filter/Makefile            builds a universal (arm64 + x86_64) binary
ppd/Brother-DCP-T420W.ppd  generated — edit the generator, not this
scanner/brscan.swift       eSCL scan client, native and dependency-free
scanner/Makefile           builds brscan universal
airprint/brairprint.c      publishes the queue as AirPrint, for iOS clients
airprint/Makefile          builds brairprint universal
packaging/build-pkg.sh     builds the double-clickable installer
packaging/scripts/         pkg pre/postinstall (creates the print queue)
packaging/scripts-sharing/ postinstall for the optional sharing component
packaging/launchd/         the brairprint LaunchDaemon plist
scripts/genppd.swift       builds the PPD from the printer's own attributes
scripts/probe.sh           dumps a printer's IPP capabilities
test/make_testpage.swift   generates the A4 test page
test/pwgdump.swift         decodes PWG Raster page headers
test/pwg2png.swift         decodes a PWG stream back to PNG
test/Runner.swift          offline Swift test runner and regression suites
install.sh, uninstall.sh
PITFALLS.md                everything that bites, printing and scanning
```

## Verification

Build all binaries and run the offline regressions, PPD validation, and shell
syntax checks together:

```sh
make check
make lint
```

`make lint` runs strict Clang/Swift compiler checks, the Clang static
analyzer, and formatting verification using `.clang-format`, `.swift-format`,
and `.editorconfig` (plus `shellcheck` if installed). `make format` applies
the C and Swift formatters in place.
The build has been checked with Apple Swift 6.4 and Apple Clang 21;
the minimum macOS 11 deployment target is retained. Building with that
target does not substitute for runtime testing on macOS 11.

It checks raster padding, colour conversion and malformed geometry, plus
scanner option validation, job URLs, error cleanup, cancellation, PDF dimensions
and image processing using
a loopback eSCL server. It never discovers or operates a physical printer.
The macOS PDF pipeline tests also verify quality, borderless paper, and odd/even
page selection and page order through `cgpdftoraster`.
`BROTHER_FILTER` and `BROTHER_SCANNER` can point to sanitizer builds or binaries
extracted from an installer package. Set `BROTHER_PPD` to test the packaged PPD.

### Device limits and error handling

The final filter enforces the DCP-T420W's supported 300×300 and 600×600 dpi
PWG resolutions and its 88.9–215.9 mm wide, 127–355.6 mm long media range.
It rejects oversized raster bands, invalid image offsets, unbounded row
padding, and conflicting PPD options such as borderless plain paper. Copies
must already be expanded by the renderer, as requested by `cupsManualCopies`;
the filter rejects a second per-page copy multiplier. Cancellation and closed
output pipes stop conversion, and incomplete pages are not counted as finished.
An incomplete or invalid subsequent page header fails the job even if earlier
pages were converted successfully. Normal EOF between pages remains valid for
CUPS, PWG and AirPrint URF input.

Regression tests cover every advertised paper size, landscape rendering,
1/10/11-copy jobs, Apple's PWG/URF output, malformed input, cancellation, and
broken output pipes. Whole-point PWG media dimensions are reconciled with
the pixel extent. PDF/image page accounting is left to Apple's renderer;
the final filter counts direct raster jobs, avoiding duplicate sheet counts.
These are offline format and behavior checks, not a hardware thermal test.
The driver sends standard PWG Raster over CUPS/IPP and does not control motor
current, printhead drive signals, or thermal protection. No fixed page-delay
policy is imposed: host-side delays cannot guarantee that a buffered printer
pauses its mechanism.

After upgrading, verify the package receipt and the executable actually used
by CUPS; updating a repository checkout alone does not replace the installed
filter:

```sh
pkgutil --pkg-info com.hwisu.dcp-t420w
shasum -a 256 /usr/libexec/cups/filter/rastertobrother
```

The behavior follows the [CUPS filter interface](https://openprinting.github.io/cups/doc/api-filter.html)
and the [PWG Raster client requirements, section 6.4](https://ftp.pwg.org/pub/pwg/candidates/cs-ippraster10-20120420-5102.4.pdf).

The driver was checked without printing, by decoding its own output:

```sh
make tools
./build/make_testpage > test/testpage-a4.pdf
PPD=ppd/Brother-DCP-T420W.ppd /usr/libexec/cups/filter/cgpdftoraster \
    1 me test 1 "" test/testpage-a4.pdf > /tmp/page.cups
PPD=ppd/Brother-DCP-T420W.ppd ./filter/rastertobrother \
    1 me test 1 "" < /tmp/page.cups > /tmp/page.pwg
./build/pwgdump /tmp/page.pwg          # header fields
./build/pwg2png /tmp/page.pwg /tmp/page.png --scale 7
```

Confirmed: A4 at 600 dpi decodes to 4961×7016 `srgb_8` with every row
well-formed; `ColorModel=Gray` and `cupsPrintQuality=Draft` produce 2480×3508
`sgray_8`; colour input forced to mono converts with correct Rec. 601 luma.
The resulting stream was then sent to the printer over IPP and came back
`job-completed-successfully`, and the printed sheet was scanned back in to
confirm colour, greys, fine lines and text all survived the round trip.

On the scan side, `--mode lineart --rotate 180`, `--mode gray --crop a6` and
`--raw` were each run against the hardware and the output checked by decoding
it back to an image.

## Adapting to a sibling model

Run `scripts/probe.sh` against the other printer, update the `media` table and
margin constants in `scripts/genppd.swift` to match what it reports, regenerate,
and reinstall. Any Brother that lists `image/pwg-raster` in
`document-format-supported` should work the same way.
