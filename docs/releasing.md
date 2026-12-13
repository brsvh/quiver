# Releasing Quiver

## 0.6.0 release candidate

The four roadmap milestones are merged in main at `e70eca902`.
The [full integration run](https://github.com/vidjuheffex/quiver/actions/runs/49168809717)
passed all 19 jobs (17 test lanes plus plan/result). ERT on Emacs 30.2
reported 159 expected passes, 9 platform/version skips and zero unexpected
results; package-lint reported zero errors and warnings. The existing
checkdoc/byte-compiler warnings are advisory, including generated package
metadata and dynamically loaded development-fixture functions. The dense
24-reference obstacle-routing fixture evaluated 328 candidates in about
636 ms in the X11 lab; identical measured input incurred no new scoring.
That is a CI fixture timing, not a desktop latency guarantee.

The [release preparation PR](https://github.com/vidjuheffex/quiver/pull/39)
merged after a [green full-matrix run](https://github.com/vidjuheffex/quiver/actions/runs/49171584181).
The maintainer reported successful graphical NS and cross-file smoke checks,
then encountered an intermittent native abort. The [NS stability correction](https://github.com/vidjuheffex/quiver/pull/40)
merged at `fe409c53` after [both macOS lanes passed](https://github.com/vidjuheffex/quiver/actions/runs/49174493720)
and the maintainer reported the rebuilt cross-file demo worked.
These are maintainer-reported desktop results, not exhaustive crash validation.

Require a green full-matrix run on the final candidate and verify the
merged tree is identical to the tested tree before tagging v0.6.0.
Mixed-DPI tests cover single-frame moves and independent frames at the
tested scales; simultaneous multi-frame mixed-monitor moves are not
claimed as verified.

## Release checklist

- [ ] Review all changes as the human maintainer, including the AI-assisted source.
- [ ] Ensure all CI jobs are green, including actual archive build/install and package-lint checks.
- [ ] Review checkdoc and package-lint warnings; fix or explain relevant issues.
- [ ] Smoke-test Eglot, Emacs Lisp, point/hover, window transitions and native rebuild in graphical macOS Emacs. For 0.6.0, run `make ns-gui-smoke`, including real reference clicks, F8 stage transitions, and the final automatic two-frame lifecycle checks. The headless CI layer and handle tests are not a GUI test.
- [ ] Verify the end-to-end visible-window suite on X11, Wayland and Windows, including independent recovery and cleanup. For 0.5.0 the feature integration passed [all 17 CI jobs](https://github.com/vidjuheffex/quiver/actions/runs/49093752336); recheck the release commit.
- [ ] Verify all three native Windows GUI lanes, including the installed build and worker-loss recovery. Where available, smoke-test on a physical Windows desktop; CI uses Windows Server 2025 with native Emacs 30.2 x64.
- [ ] Review the existing real Eglot demo GIF in the README and capture a new cross-file or multi-frame screenshot/recording for 0.6.0 if available.
- [ ] Confirm version in quiver.el and CHANGELOG.md.
- [ ] Merge the release preparation PR.
- [ ] Tag the reviewed version (for example, `v0.2.0`) and push the tag.
- [ ] Publish a GitHub release with notes and no prebuilt native binary.
- [ ] Submit a single-recipe PR to MELPA, following its [current contributor guidelines](https://github.com/melpa/melpa/blob/master/CONTRIBUTING.org).

The proposed recipe is [packaging/melpa/quiver](../packaging/melpa/quiver).
It intentionally ships source, not prebuilt binaries. Installing the package
must not invoke a compiler, start a language server, or load lsp-mode.

## Local validation

With Emacs 31.1 and separately installed package-lint, package-build, lsp-mode
and Python 3:

```sh
make byte-compile
make test
make package-smoke
make lsp-mode-test
make package-lint
make melpa-smoke
```

On macOS also run `make native-smoke` and `make ns-gui-smoke` using a graphical NS Emacs executable. The latter opens two independent splits, then public same-document spanning fixtures in both orientations. After those interactive stages, it runs a real two-frame lifecycle fixture with frame switching, same/different documents, visibility changes, renderer recovery and deletion. Watch for the final multi-frame smoke success message. Click the indicated reference glyphs and follow its prompts with `F8` (on Macs with media keys, Fn+F8). Verify the spanning paths, shrink, hide, restore and final clear visually. Verify visible arrows and physical clicks. Do not use the minibuffer between stages: it deliberately suspends automatic annotations.

For the cross-file desktop check, use a separate fresh graphical Emacs:

```sh
make cross-file-demo
```

This development-only command needs Git and Python 3, but no external
language server. Real Eglot manages `definition.qv` and `reference.qv`
in a temporary project and uses the deterministic stdio fixture. Click
`linked` in each split and press F8 (Fn+F8 if needed); require the PASS
message and visually verify the arrow starts in the definition document
and ends in the reference document. Insert an extra Unicode character
before the definition identifier, then click the reference and press F8
again. The fresh arrow must reach the shifted definition, not a stale
location. With point still on the reference, scroll or temporarily
replace the definition's view: the arrow must disappear, and returning
the visible document must restore it. Quit the demo without saving any
fixture edits.

### NS event-loop stability gate

A maintainer's Emacs 31.1/macOS 15.8.3 crash report identified an
Objective-C `AutoreleasePoolPage::badPop` abort in Quiver's
`module_state` during the geometry timer callback. The NS host
can drain/recreate its outer pool while processing input; a module
must not hold its own nested pool across host API calls. Native
operations now use the host's autorelease pool and return scalar
state snapshots or copied UTF-8 bytes. The native smoke additionally
rotates a mock host's actual autorelease pool during state encoding.

After rebuilding, launch a fresh graphical Emacs using
`make cross-file-demo`. With the drawing active, exercise normal
clicks, F8, screenshot shortcuts, Mission Control, focus switching
and leaving the editor idle through geometry timer callbacks.
Repeat the graphical NS smoke. Neither the synthetic pool regression
nor a successful arrow alone proves that the original intermittent
desktop crash is resolved; verify that there is no new native abort.

The graphical checks are not inferred from headless CI. The native layer and ABI tests alone do not validate the desktop. On Linux run the native and alpha GUI checks in the [X11 lab](linux-development.md) and the [Wayland lab](wayland-development.md). On Windows use
`M-x quiver-build-native` or `build-windows.ps1` with the Visual C++
x64 build tools and run the GUI checks described in the
[Windows lab](windows-development.md). The MELPA smoke
test adapts only the recipe's fetch location to an isolated local Git clone
of the committed checkout, and adds a temporary version tag to that clone.
It builds and installs both a snapshot and release archive in fresh Emacs
processes, checks the native source layout and verifies optional dependencies
stay unloaded. It never publishes a tag or modifies the repository.

After the real tag exists, validate the unmodified GitHub recipe in the
MELPA repository with `make recipes/quiver` and
`MELPA_CHANNEL=stable make recipes/quiver`, and install the resulting archive.

MELPA asks for AI-assistance attribution and substantive human review before
submission. The source headers disclose ChatGPT assistance. Attribution is
not a substitute for maintainer review. Upstream acceptance is a separate
process and must not be represented as complete before approval.

### CI during development

CI automatically selects affected platforms on pull requests and pushes to
`main`. X11-only changes run the X11 lab (including ERT); Windows and
Wayland changes run their native lanes plus one portable ERT lane; macOS-only
changes run the two macOS lanes. Changes to shared code, build/workflow
configuration, packaging or unknown files use the full matrix. Documentation
alone needs no native jobs. The shared Cairo screenshot helper selects both
X11 and Wayland. A newer commit cancels an obsolete run, and one failed lane
cancels the remaining matrix jobs. X11 stops at its first failed scenario.

For a targeted diagnostic run, select a scope in Actions → CI → Run workflow
or use `gh workflow run CI --ref BRANCH -f scope=x11` (also `wayland`,
`windows`, `macos`, `lisp`, or `packaging`). Manual targeted runs are
not release evidence. Release branches named `release/...`, version tags,
and manual `scope=full` runs select all 17 test lanes. Require a successful
full run on the release commit before tagging. If configuring a required
branch check, use the stable `CI result` job, not every optional lane name.
