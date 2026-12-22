# Microsoft-signed drivers

Each folder here holds one DeveIscsiBootLink driver set that Microsoft signed (attestation signing in Partner
Center). The newest set is what a Stable release ships. CI never signs anything itself.

```
signed-drivers/
  1.0.25.0/                            the driver's four-part version: the CI build its package came from
    Signed_1152921505702726989.zip     exactly as Partner Center returned it
    NOTES.md                           optional: submission, return and checks
```

## Adding a new set

1. **Pick the build.** Every CI build attaches its unsigned driver package to its GitHub release:
   `DeveIscsiBootLink-<version>-x64-attestation-unsigned.cab`, with its manifest (`.json`) beside it. Use a master
   build (tag `1.0.N-beta`, driver version `1.0.N.0`) whose driver the maintainers agreed to ship and that passed hardware qualification
   (docs/Lab.md).
2. **Have it signed.** Submit that CAB in Partner Center (attestation signing, test-signing options unchecked) and
   download the signed result. Never submit the Lab ZIP.
3. **Commit it.** Create `signed-drivers/<version>/` with that four-part `<version>` (for tag `1.0.25-beta`:
   `signed-drivers/1.0.25.0/`), put the downloaded zip in it unchanged,
   and push to master. The push builds only the usual beta release; it never builds a Stable one.
4. **Release it.** When you want the Stable release, run the workflow by hand on master: Actions,
   "GitHubActionsBuilds", Run workflow, branch `master`, tick *signed_release*. That run takes the newest set here
   plus master's installation scripts and documentation, and **publishes it at once** as the latest release, under the
   driver's own version: the driver of `1.0.25-beta` becomes Stable release `1.0.25`. The run makes no beta release.

Each driver version is released once. The run stops if its Stable release already exists, so it never replaces files
people may have downloaded. A next Stable release needs a newly signed driver version.

## If the workflow says “Signed driver is outdated”

The **Verify and package the newest signed driver set** step stops the Stable release before packaging. The run
summary lists which driver inputs changed and names the replacement CAB. This manual run already built it: download
the `DeveIscsiBootLink-attestation-<version>-unsigned` artifact from the same run and follow steps 2–4 above with the
CAB inside it. The version folder must match the build that produced the CAB.

## What the signed build checks

`build/Build-SignedRelease.ps1` finds the newest folder and the submission it came from (a release asset, or the
Actions artifact while it is kept). `build/Import-Signed.ps1` then refuses to package unless all of these hold:

- The submission CAB matches its manifest, and the returned zip is the committed one.
- The returned driver is the submitted binary with Microsoft's signature added and nothing else changed, the INF is
  the submitted one, and the version and symbols match.
- Windows accepts the signatures without test mode (Microsoft Windows Hardware Compatibility Publisher, kernel
  policy), and the catalog lists the submitted INF and SYS.
- **The driver sources are unchanged since the commit the driver was built from** (`driver/`, `build/Build.ps1`,
  `build/packages.config`, `build/Drivers.ddf`), and that commit is in master's history. A Stable release can never
  pair new driver code with an old signature.

## Rules

- One folder per driver version, named exactly like the four-part version (`1.0.25.0`, no leading zeros). Only the zip and
  optional `.md` notes belong in it.
- Commit only sets the maintainers approved for release. A signed kernel driver cannot be withdrawn once it is
  published.
- To go back to the previous set, delete the newest folder and run the signed build again. That works only while the
  older set still matches the driver sources.
