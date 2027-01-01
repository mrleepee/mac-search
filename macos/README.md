# Mac Search

An app that searches the files on this Mac and exported mail from one box. This Apple Silicon preview runs on macOS 14 or later. Building it needs a Swift 6 toolchain and Rust. Build and open it from the repository root.

```bash
./macos/build.sh --open
```

The script runs the synthetic checks, builds the search engine and the menu-bar app in `target/mail` and applies a local ad hoc signature. It does not install a login item. Indexing starts when you ask for it. Once an index exists, opening the app also starts the background indexer.

## Search everything

The search window opens with the app. Closing it leaves the app in the menu bar: click the magnifying glass, or open the app again if the icon is hidden. Choose **Index this Mac** to add files and **Open exported mail** to add mail. The line under the box says what is being searched.

Type `lease` and one list shows files with that name, files with that text inside, and mail about it, best first. Results update as you type. Text inside files joins in from three letters on, a moment after the rest. Messages of one conversation share a line.

- **Order.** Whole words come before parts of words. A name or subject counts for more than text inside. Recent results move up a little, and files in caches, packages and system folders move down. The best result of each kind stays within the first five, unless it is only a loose match on a name. Once you pick a result, the list keeps its order and later results join below.
- **Filters.** A file filter such as `ext:pdf` leaves mail out. A mail filter such as `from:alex` leaves files out. With both, nothing can match, and the app says so.
- **Look in.** **All** is the start. **Names**, **Contents** and **Mail** search one place only. **Mail** with nothing typed lists every message, and adds **Threads** and the sort order.
- **Keys.** The arrow keys pick a result and Return opens it: a file in its app, a message in Apple Mail. Right-click a file for **Show in Finder** and **Copy path**, or drag it out.

## Ask a question

Type a question that ends in a question mark and press Return, or choose **Ask** (⌘Return). Mac Search looks for passages in your files and mail, and a language model on this Mac answers from those alone. The list then shows each file and message the answer rests on, with the words marked. Return opens the selected one, and typing goes back to searching.

- **The model.** Answers need [Ollama](https://ollama.com) running, with a model on this disk: `ollama pull qwen3.5:4b`. The largest one that fits in a quarter of the memory is used. To choose another, run `defaults write com.mrleepee.mac-search answerModel NAME`.
- **Privacy.** Questions and passages go to Ollama at `127.0.0.1`, past any proxy, and never to a model that Ollama lists as remote. They are not kept by Mac Search.
- **Proof.** The model must quote its sources. A quote that is not in them is dropped, and an answer without any is not shown. Numbers that the sources do not have are pointed out. An answer can still be wrong, so read the marked words.
- **What is read.** Notes and other plain text (`.txt`, `.md`, `.csv` and the like, up to 1 MB each) in your home folder but not in iCloud Drive, PDFs and scans that have been read, and the mail that is open. The line under the answer says what was left out. **Names**, **Contents** and **Mail** narrow it down: the first two to files, the last to mail.
- **How.** Passages are found by their words, and by other words the model suggests, not by meaning. If nothing is found, try the words that the document would use.
- **Checks.** `target/mail/AnswerTests target/release/fsearch --ask` puts questions about made-up papers to the model and prints its answers.

## Follow a document

Select a file and choose **History**, or choose **History** beside an attachment of a message. Mac Search shows who sent the document and to whom, where its copies are, its other versions, and which one is probably final. **Back** (⌘[) returns to the result.

- **Copies** are found by their contents, so a copy under another name counts too. Plain text with other line endings counts as the same, but is found only under a similar name.
- **Versions** have a similar name, such as `lease v2` and `Lease signed (1)`, and share at least half of their wording. PDF, Word, RTF, OpenDocument and plain text can be compared with each other. Scans, Pages and Excel files, pictures and very short texts cannot, so those with a similar name are listed under **May belong to it**. So are similar documents with another name from the same conversation.
- **Which is final** goes by names (signed, then final, then the version number), and dates. When these disagree, no version is named and the signs are listed. That is also so when something that could not be compared, such as a signed scan, may be the final one, or when no name says signed or final and an older version was sent later. A scan that went along in the same conversation under another name is not shown, so look there too. It is a guess from the outside: nobody can tell from a file whether it was agreed.
- **Dates** are those of the files. Copying or restoring a file can change them.
- **Limits.** Papers that repeat, such as a monthly `statement.pdf` or `Invoice 12` and `Invoice 13`, can look like versions of one document. Deleted copies are not known. At most 400 files and 400 messages are opened at each step, newest first, and no message over 64 MB. Files over 100 MB that hold no text are compared only when they have the same size. The last line says what was not looked at.
- **Privacy.** Everything happens on this Mac and nothing is kept. To compare the text of an attachment, it is put in a temporary file that only your user account can read, and removed straight after, or when Mac Search next opens if it was stopped in the middle.
- **Checks.** `target/mail/HistoryTests target/mail/DocumentReader target/release/fsearch` follows made-up documents through made-up files and mail, and asks the real engine.

## Let an AI agent ask

An AI agent can ask for something in your files or mail. You see its question, pick the lines it gets, hide words in them, and approve. It gets that text once, and nothing without you. Nothing listens for agents until you add one.

1. Choose **Agents** at the bottom of the window, type a name and choose **Add agent**. Put the settings it shows into the agent’s MCP settings, or run the command for Claude Code. They hold the agent’s key, which is shown once. Give each agent its own.
2. The agent calls `ask_user_files` with a question and a reason. A notification says who asks, and not what. **Review** opens the request and looks for the words of the question. No model takes part. Change the words to look for something else.
3. Tick lines. Click a word in a ticked line to hide it everywhere. The source is not named unless you tick that as well. The right side shows exactly what the agent will get, to the byte.
4. Choose **Approve and send**. The agent collects it with `collect_answer`, within a minute.

- **What the agent can tell.** Until five minutes have passed, it only hears that you have not decided. After that, a refusal, an empty search, an absent user and a made-up receipt all look the same.
- **What ends an approval.** It lapses after a minute, when the file’s contents change, when the screen locks, when the agent disconnects or is removed, when mail or the text of documents is cleared, and when you take it back.
- **Limits.** Three open requests, eight connections and twenty requests an hour for each agent, and 16 KiB for each approval. Searching covers what **Ask** covers.
- **Passwords and keys.** Lines that look like one cannot be ticked, and files named for them are left out. This is a guess from how they look and misses some, so read what you send.
- **History.** Who asked, when, and how much was sent, for 30 days. Questions and text are not kept.
- **What this does not stop.** An agent that can open your files itself, or run commands as you, does not need to ask. `fsearch mcp` also searches files without asking, so do not give that to an agent that should ask. The key tells agents apart, but an agent that can read another’s settings could use its key. Approved text may go on to the company that runs the agent.
- **Checks.** `target/mail/ApprovalTests target/release/fsearch` has two made-up agents ask through the real connection.

## Search files

| Example | Finds |
|---|---|
| `invoice ext:pdf` | PDFs with invoice in the name |
| `report in:~/Documents mtime:<7d` | Recent reports in one folder |
| `type:image size:>5mb` | Large images |
| `break clause in:~/Documents` | That phrase inside files in one folder |

The [main README](../README.md#queries) lists every filter and what content search covers. To look inside files, filters with a name (`ext:`, `in:`), `*.ext` and `!folder/` pick the files and everything else is one phrase to find. `git:` filters need an `in:` folder.

- **Full Disk Access.** macOS hides some folders from apps. To include them, add Mac Search under System Settings → Privacy & Security → Full Disk Access, then choose **Check again**. Grant it again after each rebuild, because the ad hoc signature changes.
- **Background indexer.** The app starts the bundled `fsearch` daemon, which shares one index with the command line and its MCP server. It keeps running after **Quit** so the index stays current. Stop it with `target/release/fsearch stop`, also after a rebuild to move to the new version. If you installed the login agent with `fsearch install --login`, that copy does the indexing: it restarts after `stop`, and it is the one that needs Full Disk Access. The index is in `~/Library/Application Support/FSearch`.
- **Checks.** `target/mail/FileTests target/release/fsearch` runs real searches against a temporary index. It lists the whole disk once.

## Search PDFs and scans

Choose **Read them** in the offer under the search box, or **Documents → Read PDFs and scans**. From then on, text inside them joins the same list, with the page it is on.

- **What is read.** PDFs anywhere in your home folder, and pictures (PNG, JPEG, HEIC, TIFF) over 20 KB in Desktop, Documents, Downloads and iCloud Drive. Hidden folders, app packages, `node_modules` and most of `~/Library` are left out, and so are the folders in `content-skip.txt`. Without Full Disk Access, Desktop, Documents, Downloads and iCloud Drive are left out too. Files that are only in iCloud are not downloaded.
- **When.** Text stored in PDFs is taken straight away. Scans and pictures need text recognition, which waits until the Mac is plugged in and has been idle for two minutes. **Documents → Read waiting scans now** starts it at once. Reading happens while Mac Search is running. The menu also counts what could not be read.
- **Matching.** Words must appear in the order typed, on one page. Case, accents and punctuation do not matter, and the last word may be unfinished. Parts inside a word are not found, so `lease` does not find `sublease`. `grep:` and `regex:` do not look inside documents. Text recognition makes mistakes, above all with handwriting and poor scans.
- **Privacy.** Apple’s PDFKit and Vision do the reading on this Mac, and nothing is sent anywhere. The text is kept unencrypted in `~/Library/Application Support/Mac Search`, readable only by your user account and left out of Time Machine. It is not shared with the command line or the MCP server. **Documents → Stop and delete their text** removes it.
- **Limits.** The first 5,000 pages of a document are read. PDFs with a password are not.
- **Checks.** `target/mail/DocumentTests target/mail/DocumentReader target/release/fsearch` reads generated PDFs and scans, and searches them through the real engine.

## Search mail

Choose **Mail** beside the search box, then **Try sample mail**. Try `from:alex subject:"lease renewal" after:2026-09-01 has:attachment`. It should find Alex’s original message and the name of the PDF.

## Choose your own mail

1. In Apple Mail, select a mailbox of any size and choose **Mailbox → Export Mailbox**. Save the export in a private local folder outside workspaces available to agents. The exported files remain on disk and are subject to existing filesystem permissions and other indexers.
2. In Mac Search, choose **Open exported mail**, or **Mail → Replace** when mail is already open. Select the exported .mbox package, a standard .mbox file or individual .eml messages. Multi-selection is supported. Each selection replaces all prior messages. You can search while a large export is still being read, and the results fill in.
3. Use **Open in Mail** on a message with a Message-ID to ask Apple Mail to locate the original. This depends on the message still being available in Mail. The preview does not read Mail’s private database.
4. **Mail → Clear mail** removes the selection from the app. Quit to end the app. Keep the export where it is while you search, because message text is read from it when shown. Delete exports separately when finished. Mail search writes no message database, query history or search logs and provides no network interface. Agents get only the lines that you [approve](#let-an-ai-agent-ask).

## Mail search terms

Results update on every keystroke. A filter that is still being typed, such as `after:2026-0`, is ignored until it is complete.

| Example | Behaviour |
|---|---|
| `from:soifa` | Allows a one-letter typo for names of five letters or more |
| `to:sam body:"break clause"` | Requires both the recipient and the exact phrase |
| `after:2026-09-01 before:2026-10-01` | September in local time. Start inclusive, end exclusive |
| `mailbox:Inbox account:work` | Matches the export name and Delivered-To or X-Original-To when available |
| `has:attachment attachment:pdf` | Searches attachment names only |

Bare words search subjects, senders, recipients, filenames and body text. Quoted replies are included. Relevance favours subjects over body text. Threads group matching messages by the first References ID or In-Reply-To. Results are deduplicated by Message-ID after filtering.

## Mail limits

This is a snapshot. Re-export and replace to see changes. There is no limit on the size of the selection. Searchable text is held in memory, so memory use follows the amount of text and not the size of attachments. Only the first 64 MiB of a message is read. If the export is moved or changed while open, choose it again. The text-only parser handles common MIME formats, UTF-8, encoded headers and basic HTML. When a message has both plain text and HTML versions, only the plain text is searched. Unusual encodings, malformed exports and encrypted bodies may be incomplete. Header-derived account labels can differ from Mail’s account names. The preview displays up to 12,000 characters per message. Search uses a normalised in-memory copy of the text. Run `target/mail/MailTests --bench 700` to time a generated 700 MiB mailbox.

Only synthetic mail has been tested. Live sync, automatic mailbox discovery and searching inside attachments are outside this preview.
