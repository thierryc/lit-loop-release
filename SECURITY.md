# Reporting security issues

Please report privately to the maintainer if an issue involves credentials, routing, local file access, model downloads or update signing. For a private beta, use the private channel through which the maintainer invited you. Once private vulnerability reporting is enabled on GitHub, use **Security → Report a vulnerability** in this repository. Confirm the form is private before submitting sensitive details.

Include the Lit Loop build number, macOS version, affected backend, network mode, and what happened. Substitute synthetic prompts and placeholder paths. Omit account tokens, the private loopback URL, model-server access tokens, recovery receipts, private signing keys and personal recordings. Share a minimal description first if a diagnostic file may contain sensitive material.

If credentials were exposed, revoke them at the issuing service. For a standalone model-server token, stop the server and restart it, then copy the new connection details. If Codex is still routing through a stopped service, use the [recovery guide](docs/codex-recovery.md). Download app updates through the signed feed or the project’s GitHub Releases page.
