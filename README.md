# NxPoc

Proof of concept for running code prepared at build time on iOS without JIT, the way nxnative does. Contains no game content.

It tests on the device: embedded code via `vm_remap`, a copy-on-write remap of an rw segment, refusal of runtime code, effective entitlements, the provisioning profile, available memory, virtual address reservations, Metal (GPU families, BC textures, Metal 4, 120 Hz), threads and controllers.

Build: the `ios-poc` workflow (manual) or `bash build.sh` on a Mac. Three IPAs:

| IPA | Entitlements requested |
|---|---|
| `NxPoc-A-memory.ipa` | `increased-memory-limit` |
| `NxPoc-B-memory-va.ipa` | `increased-memory-limit` + `extended-virtual-addressing` |
| `NxPoc-C-none.ipa` | none (control) |

The log appears on screen and in `Documents/poc_log.txt` (Files app → On My iPhone → NxPoc).
