# stalwart-activate

Activates Stalwart Mail Server 1.x Enterprise features on your own server by
replacing the embedded license-verification public key with a local Ed25519
key and installing a locally signed license.

## Usage

Run as root inside the Stalwart container (tested on Proxmox VE LXC, Stalwart
1.3.1):

```bash
/opt/stalwart-activate.sh
```

## What it does

1. Generates a local Ed25519 key pair under `/opt/stalwart-activation` if one
   does not already exist (and reuses it on later runs).
2. Patches the embedded license public key in the Stalwart binary. The key is
   located by content (inside read-only ELF data sections), not by hard-coded
   offsets, and the current unpatched binary is backed up as
   `<binary>.orig` before patching.
3. Temporarily enables Stalwart's built-in recovery admin, reads the server's
   `defaultHostname`, signs a local Enterprise license for that hostname, and
   installs it through the JMAP management API.
4. Verifies Enterprise is active, removes the temporary recovery admin, and
   restarts Stalwart normally.

## Version support

The license format, embedded verification key, recovery admin environment
variable, and JMAP management API were checked against all Stalwart 1.x tags
and the official x86_64 Linux release binaries from **1.0.0 through 1.3.2**.
The binary key-location logic handles the 16-byte split constant layout used
by those builds, as well as contiguous 32-byte or split 8-byte layouts.

## Safety behavior

- Refuses to run on non-1.x versions.
- Patches only when the embedded key layout is found unambiguously; otherwise
  leaves the binary untouched and exits with an error.
- Backs up the current unpatched binary before patching and rolls it back if
  Stalwart fails to start before the license is installed.
- Restores the original environment file on every exit path, including errors
  and interrupts, and removes the temporary recovery admin.
- Verifies the installed license signature before submitting it, verifies that
  Enterprise features are active, and checks service health and journal
  messages after the final restart.
- Uses a lock file so two runs cannot overlap.
- Re-running on an already activated server is safe: the binary patch is
  detected and skipped, the existing signing key is reused, and the license is
  refreshed.

## Re-applying after updates

Stalwart binary updates replace the patched binary. Re-run the script after an
update; it backs up the new binary, re-applies the patch, and reuses the
existing local signing key and license.

## Requirements

`bash`, `python3`, `openssl` 3.x (for Ed25519 signing), `curl`, `systemctl`,
and `flock`.

## Environment overrides

Binary, config, and environment file paths are auto-detected from the systemd
service (`ExecStart` and `EnvironmentFiles`); the defaults below are fallbacks.

| Variable | Default |
| --- | --- |
| `STALWART_SERVICE` | `stalwart` |
| `STALWART_BINARY` | auto-detected (fallback `/opt/stalwart/stalwart`) |
| `STALWART_CONFIG_FILE` | auto-detected from service arguments |
| `STALWART_ENV_FILE` | auto-detected (fallback `/opt/stalwart_data/etc/stalwart.env`) |
| `STALWART_ACTIVATION_DIR` | `/opt/stalwart-activation` |
| `STALWART_API_URL` | auto-probed (`https://127.0.0.1:443/jmap/`, `http://127.0.0.1:8080/jmap/`, ...) |
| `STALWART_VERIFY_URL` | `<api-base>/api/token/tracing` |

## Notes

- The private signing key is generated on the server and is never stored in
  this repository.
- The original environment file is restored automatically when the script
  exits.
