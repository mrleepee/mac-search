# Mac Search for Mail

This Apple Silicon preview runs on macOS 14 or later with a Swift 6 toolchain. Build and open it from the repository root.

```bash
./macos/build.sh --open
```

The script runs the synthetic Mail checks, builds the menu-bar app in `target/mail` and applies a local ad hoc signature. It does not install a login item or start the Rust daemon.

Click the magnifying glass in the menu bar and choose **Try sample mail**. Try `from:alex subject:"lease renewal" after:2026-09-01 has:attachment`. It should find Alex’s original message and the name of the PDF.

## Choose your own mail

1. In Apple Mail, select a mailbox of any size and choose **Mailbox → Export Mailbox**. Save the export in a private local folder outside workspaces available to agents. The exported files remain on disk and are subject to existing filesystem permissions and other indexers.
2. In Mac Search, choose **Open exported mail** or **Replace**. Select the exported .mbox package, a standard .mbox file or individual .eml messages. Multi-selection is supported. Each selection replaces all prior messages. You can search while a large export is still being read, and the results fill in.
3. Use **Open in Mail** on a message with a Message-ID to ask Apple Mail to locate the original. This depends on the message still being available in Mail. The preview does not read Mail’s private database.
4. **Clear mail** removes the selection from the app. Quit to end the process. Keep the export where it is while you search, because message text is read from it when shown. Delete exports separately when finished. The app writes no message database, query history or search logs and provides no network or agent interface.

## Search

Results update on every keystroke. A filter that is still being typed, such as `after:2026-0`, is ignored until it is complete.

| Example | Behaviour |
|---|---|
| `from:soifa` | Allows a one-letter typo for names of five letters or more |
| `to:sam body:"break clause"` | Requires both the recipient and the exact phrase |
| `after:2026-09-01 before:2026-10-01` | September in local time. Start inclusive, end exclusive |
| `mailbox:Inbox account:work` | Matches the export name and Delivered-To or X-Original-To when available |
| `has:attachment attachment:pdf` | Searches attachment names only |

Bare words search subjects, senders, recipients, filenames and body text. Quoted replies are included. Relevance favours subjects over body text. Threads group matching messages by the first References ID or In-Reply-To. Results are deduplicated by Message-ID after filtering.

## Limits

This is a snapshot. Re-export and replace to see changes. There is no limit on the size of the selection. Searchable text is held in memory, so memory use follows the amount of text and not the size of attachments. Only the first 64 MiB of a message is read. If the export is moved or changed while open, choose it again. The text-only parser handles common MIME formats, UTF-8, encoded headers and basic HTML. When a message has both plain text and HTML versions, only the plain text is searched. Unusual encodings, malformed exports and encrypted bodies may be incomplete. Header-derived account labels can differ from Mail’s account names. The preview displays up to 12,000 characters per message. Search uses a normalised in-memory copy of the text. Run `target/mail/MailTests --bench 700` to time a generated 700 MiB mailbox.

Only synthetic data has been tested. Live sync, automatic mailbox discovery, attachment contents, agent sharing and approval controls are outside this preview.
