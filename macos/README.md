# Mac Search

A menu-bar app that searches the files on this Mac and exported mail. This Apple Silicon preview runs on macOS 14 or later. Building it needs a Swift 6 toolchain and Rust. Build and open it from the repository root.

```bash
./macos/build.sh --open
```

The script runs the synthetic checks, builds the search engine and the menu-bar app in `target/mail` and applies a local ad hoc signature. It does not install a login item or start indexing.

## Search files

Click the magnifying glass in the menu bar, stay on **Files** and choose **Index this Mac**. Results update as you type. **Names** finds files and folders, **Contents** finds text inside them.

| Example | Finds |
|---|---|
| `invoice ext:pdf` | PDFs with invoice in the name |
| `report in:~/Documents mtime:<7d` | Recent reports in one folder |
| `type:image size:>5mb` | Large images |
| `break clause in:~/Documents` with **Contents** | That phrase inside files |

The [main README](../README.md#queries) lists every filter and what content search covers. Use the arrow keys to pick a result and Return to open it. Right-click for **Show in Finder** and **Copy path**, or drag a result out.

- **Full Disk Access.** macOS hides some folders from apps. To include them, add Mac Search under System Settings → Privacy & Security → Full Disk Access, then choose **Check again**. Grant it again after each rebuild, because the ad hoc signature changes.
- **Background indexer.** The app starts the bundled `fsearch` daemon, which shares one index with the command line and its MCP server. It keeps running after **Quit** so the index stays current. Stop it with `target/release/fsearch stop`, also after a rebuild to move to the new version. The index is in `~/Library/Application Support/FSearch`.
- **Checks.** `target/mail/FileTests target/release/fsearch` runs real searches against a temporary index. It lists the whole disk once.

## Search mail

Choose **Mail** at the top of the window, then **Try sample mail**. Try `from:alex subject:"lease renewal" after:2026-09-01 has:attachment`. It should find Alex’s original message and the name of the PDF.

## Choose your own mail

1. In Apple Mail, select a small mailbox and choose **Mailbox → Export Mailbox**. Save the export in a private local folder outside workspaces available to agents. The exported files remain on disk and are subject to existing filesystem permissions and other indexers.
2. In Mac Search, choose **Open exported mail** or **Replace**. Select the exported .mbox package, a standard .mbox file or individual .eml messages. Multi-selection is supported. Each selection replaces all prior messages.
3. Use **Open in Mail** on a message with a Message-ID to ask Apple Mail to locate the original. This depends on the message still being available in Mail. The preview does not read Mail’s private database.
4. **Clear mail** removes the selection from the app. Quit to end the app. Delete exports separately when finished. Mail search writes no message database, query history or search logs and provides no network or agent interface.

## Mail search terms

| Example | Behaviour |
|---|---|
| `from:soifa` | Allows a one-letter typo for names of five letters or more |
| `to:sam body:"break clause"` | Requires both the recipient and the exact phrase |
| `after:2026-09-01 before:2026-10-01` | September in local time. Start inclusive, end exclusive |
| `mailbox:Inbox account:work` | Matches the export name and Delivered-To or X-Original-To when available |
| `has:attachment attachment:pdf` | Searches attachment names only |

Bare words search subjects, senders, recipients, filenames and body text. Quoted replies are included. Relevance favours subjects over body text. Threads group matching messages by the first References ID or In-Reply-To. Results are deduplicated by Message-ID after filtering.

## Mail limits

This is a snapshot. Re-export and replace to see changes. Maximum selection size is 64 MiB or 25,000 messages. Messages over 12 MiB are skipped. The text-only parser handles common MIME formats, UTF-8, encoded headers and basic HTML. Unusual encodings, malformed exports and encrypted bodies may be incomplete. Header-derived account labels can differ from Mail’s account names. The preview displays up to 12,000 characters per message. Search uses a normalised in-memory copy of the text.

Only synthetic mail has been tested. Live sync, automatic mailbox discovery, attachment contents, agent sharing and approval controls are outside this preview.
