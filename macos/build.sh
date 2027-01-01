#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="$PWD/target/mail"
export MACOSX_DEPLOYMENT_TARGET=14.0
app="$output/Mac Search.app"
mkdir -p "$output" "$app/Contents/MacOS"
swift_command() {
    xcrun swiftc -swift-version 6 -target arm64-apple-macosx14.0 -module-cache-path "$output/modules" \
        -parse-as-library -warnings-as-errors -O macos/Sources/{Text,MIME,MailImport,MailSearch,Demo}.swift "$@"
}
swift_command macos/Tests/MailTests.swift -o "$output/MailTests"
"$output/MailTests"
swift_command macos/Sources/FileSearch.swift macos/Tests/FileTests.swift -o "$output/FileTests"
"$output/FileTests"
swift_command macos/Sources/{PageReader,DocumentReader}.swift -o "$output/DocumentReader"
swift_command macos/Sources/{Question,FileSearch,PageReader,Documents}.swift macos/Tests/DocumentTests.swift -o "$output/DocumentTests"
"$output/DocumentTests" "$output/DocumentReader"
swift_command macos/Sources/{FileSearch,Combined}.swift macos/Tests/CombinedTests.swift -o "$output/CombinedTests"
"$output/CombinedTests"
swift_command macos/Sources/{Question,FileSearch,PageReader,Documents,Combined,Answers,History,Models}.swift macos/Tests/ModelTests.swift -o "$output/ModelTests"
"$output/ModelTests"
swift_command macos/Sources/{Question,FileSearch,PageReader,Documents,Combined,Answers}.swift macos/Tests/AnswerTests.swift -o "$output/AnswerTests"
"$output/AnswerTests"
swift_command macos/Sources/{Question,FileSearch,PageReader,Documents,Combined,Answers,Review,Approvals,AgentModel}.swift macos/Tests/ApprovalTests.swift -o "$output/ApprovalTests"
"$output/ApprovalTests"
swift_command macos/Sources/{Question,FileSearch,PageReader,Documents,Combined,Answers,History,Models}.swift macos/Tests/HistoryTests.swift -o "$output/HistoryTests"
"$output/HistoryTests" "$output/DocumentReader"
cargo build --release --locked
swift_command macos/Sources/{Question,FileSearch,PageReader,Documents,Combined,Answers,History,Models,Review,Approvals,AgentModel,AgentView,HistoryView,SearchView,MacSearch}.swift -o "$app/Contents/MacOS/MacSearch"
plutil -lint macos/Info.plist
cp macos/Info.plist "$app/Contents/Info.plist"
# Replace, never overwrite: the indexer may be running from the old copy.
rm -f "$app/Contents/MacOS/fsearch"
cp target/release/fsearch "$app/Contents/MacOS/fsearch"
rm -f "$app/Contents/MacOS/DocumentReader"
cp "$output/DocumentReader" "$app/Contents/MacOS/DocumentReader"
codesign --force --sign - "$app/Contents/MacOS/DocumentReader"
codesign --force --sign - "$app/Contents/MacOS/fsearch"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "Built $app"
if [[ $# -gt 0 && "$1" == "--open" ]]; then open "$app"; fi
