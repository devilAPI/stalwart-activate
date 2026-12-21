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
   does not already exist.
2. Patches the embedded license public key in `/opt/stalwart/stalwart`. The
   original binary is backed up as `/opt/stalwart/stalwart.orig`.
3. Temporarily enables Stalwart's built-in recovery admin, reads the server's
   `defaultHostname`, signs a local Enterprise license for that hostname, and
   installs it through the JMAP management API.
4. Verifies Enterprise is active, removes the temporary recovery admin, and
   restarts Stalwart normally.

## Re-applying after updates

Stalwart binary updates replace the patched binary. Re-run the script after an
update; it reuses the existing local signing key in `/opt/stalwart-activation`.

## Environment overrides

| Variable | Default |
| --- | --- |
| `STALWART_BINARY` | `/opt/stalwart/stalwart` |
| `STALWART_ENV_FILE` | `/opt/stalwart_data/etc/stalwart.env` |
| `STALWART_ACTIVATION_DIR` | `/opt/stalwart-activation` |
| `STALWART_SERVICE` | `stalwart` |
| `STALWART_API_URL` | `https://127.0.0.1:443/jmap/` |
| `STALWART_VERIFY_URL` | `https://127.0.0.1:443/api/token/tracing` |

## Notes

- The private signing key is generated on the server and is never stored in
  this repository.
- The original environment file is restored automatically when the script
  exits.
