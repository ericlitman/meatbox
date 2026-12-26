# Set up HTTPS and linked hosts

In Mac Settings, open Advanced → Local Service. Keep the listener on this Mac only.
Select **Set up Tailscale HTTPS**. Review the host, port and loopback backend before
approving. The CLI reads the complete Serve configuration and conditionally adds one
tailnet-only HTTPS proxy. It starts at port 7443 and skips occupied ports. On a configuration
conflict, inspect again. Never reset Serve or enable Funnel. Use `meatbox setup remove-https`
only after moving the account to another verified endpoint. Removal requires an unchanged
mapping recorded by this installation.

Keep the Mac awake and signed in. For an always-on host, choose **Use server on another host**
and select **Install** on a linked Mac or Linux host. Review the HTTPS proposal and compare the
eight-character claim code in T3 Code. The installer verifies the archive against the app's checksum.
Only the requesting Mac can sign the five-minute owner claim. Never copy an owner credential
into a thread. A Linux user service needs login or lingering.

After cutover, choose **Add Device**. Scan the QR code or enter the displayed HTTPS address and
short code on the phone. Both devices need access to the tailnet. Keep the old route available
while other clients verify the signed move. QR pairing also works without iCloud Keychain.

Full-access linked hosts use HTTP MCP. Enabled, runnable Muse Code or Pi instances also get
one CLI publisher setup per host. The Mac grants the selected projects automatically using
a single-use grant that expires in five minutes. The installed CLI saves a private publisher
profile and links the skill. It starts no background service. If setup fails, check the host's
access and CLI version, then choose **Retry** in Settings → **T3 Code**. For manual setup,
choose **Copy setup command**, run it on the intended host, then compare the code and
approve the projects on the Mac.

See [HTTPS and enrollment](formats.md#https-and-enrollment) for the setup commands.
