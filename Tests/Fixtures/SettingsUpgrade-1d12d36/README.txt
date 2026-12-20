Synthetic Settings test profile with step-1 room overrides, written by revision
1d12d3646ff669b904651f17d715f04ca7bc1a48's (Settings redesign step 1) own ConversationStore, Settings
app-default setter and TeamSettingsPanel (scratch generator MakeSettingsStep1ProfileTests, kept in
generator/). No provider was contacted.
Rooms: Alpha (active), Bravo, Charlie, in Project "Step 1 fixture" (eve, claude, codex).
Saved by 1d12d36:
  App default · claude = model fixture-sonnet, effort medium   (setAppDefault, as Settings › Teammates)
  Alpha · codex override = effort medium                        (real key events in the 1d12d36 Team panel)
  Bravo · claude override = model fixture-opus (model only)     (setRoomOverride, the Team panel's store call)
  Charlie · claude earlier preview pick = effort low            (teamSettings, not an override)
The SQLite copy is Library.sqlite only, after a WAL checkpoint on a scratch copy (lock/shm/wal left out).
sha256: sqlite/SQLite Library/Library.sqlite 3dcc9d97d7ec6b094a06de798359f07b9e1796a182c9a00953df29a50cbaa8f6
        json/workspace.json                  c8b9592c6bbe072da08d944dd06638536047116ae616b0fb0d5bbdfb2fc696f5
To regenerate: git archive 1d12d36 into an empty folder, copy generator/*.swift.txt to Tests/ as .swift,
run SILKWIRE_UPGRADE_PROFILE_OUT=<dir> swift Scripts/test.swift MakeSettingsStep1ProfileTests there,
then checkpoint the SQLite WAL on a copy.
