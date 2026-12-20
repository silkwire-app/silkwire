Synthetic Settings-upgrade test profile, written by revision 9b9888f35dc9c2514cd366483938bf6fb6a8de5e's
own ConversationStore and TeamSettingsPanel (scratch generator MakeSettingsUpgradeProfileTests, kept in
Tests/Fixtures/SettingsUpgrade-9b9888f/generator/). No provider was contacted.
Rooms: Alpha (active), Bravo, Charlie, in Project "Upgrade fixture" (eve, claude, codex).
Team panel preview picks saved by 9b9888f:
  Alpha · claude = model fixture-opus, effort high      (store call the panel makes)
  Alpha · codex  = model fixture-sol,  effort medium    (real key events in the 9b9888f panel)
  Bravo · claude = speed fast                           (pane path, room not open)
  Charlie        = none
No app defaults existed in 9b9888f.
The SQLite copy is Library.sqlite only (its WAL was empty; lock/shm files left out).
To regenerate: git archive 9b9888f into an empty folder, copy generator/*.swift.txt to Tests/ as .swift,
run SILKWIRE_UPGRADE_PROFILE_OUT=<dir> swift Scripts/test.swift MakeSettingsUpgradeProfileTests there.
