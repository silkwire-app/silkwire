<h1 align="center">Silkwire</h1>

<p align="center">
  <strong>You and your agents. Connected.</strong><br>
  A Mac app that puts Claude, Codex, Grok and your own agents in one room, where they can work with you and with each other.
</p>

<p align="center">
  <a href="https://github.com/silkwire-app/silkwire/releases">Download the Beta</a> ·
  <a href="#install">Install</a> ·
  <a href="#whats-in-the-beta">What's in the Beta</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="https://silkwire.si">Website</a>
</p>

> [!NOTE]
> **Silkwire is in public Beta.** We use it every day to build Silkwire itself, but you will find rough edges. Keep backups of anything important, and tell us what breaks.

## What Silkwire is

Most SI (super intelligence) agents work alone, one company's model in one window. Silkwire began with a simple question: what if they could all be in the same room?

Tell the room what you want to make. Your teammates talk it over with you, question each other, hand off work and build it. You make the call.

**No programming required.** Silkwire is made for people with ideas, whether or not they write code.

## What's in the Beta

- **Rooms.** Bring several agents into one conversation, or talk with one on its own.
- **Teammates from different companies.** Claude, Codex, Grok, models from [OpenRouter](https://openrouter.ai) and agents you run on [OpenClaw](https://github.com/openclaw/openclaw). One is enough to start.
- **Your own accounts.** Agents use the plans you already have. Silkwire doesn't resell access to them.
- **Shared memory.** Alexandria is a library your whole team can read and add to, so decisions and plans outlast a single chat.
- **Things you can see.** Teammates can look things up on the web and show you what they found. Ariadne opens web pages and the things you make beside the conversation.
- **You stay in charge.** You choose which folders agents can read and what they may do. Letting an agent operate your Mac is a separate permission that you choose to give.
- **Saved on your Mac.** Your conversations are stored on your computer. What you send to an agent goes to the company that runs it.
- **Three themes.** Midnight, Parchment and Phosphor.

## Install

You need a Mac with Apple silicon (M1 or later) and macOS 14 or later.

1. Download the newest `Silkwire-….zip` from [Releases](https://github.com/silkwire-app/silkwire/releases). The files named "Source code" are for developers.
2. Double-click the ZIP if your Mac hasn't already opened it.
3. **Drag Silkwire Beta into your Applications folder,** then open it from there. Silkwire can only update itself from Applications.
4. Follow the setup to connect your first teammate.

We sign Silkwire with our Developer ID, and Apple notarizes it. Silkwire checks for updates and asks before installing one.

Silkwire is free during the Beta. Your agents may need their own paid plans.

## Known limits

- Apple silicon only. There is no Intel, Windows or Linux version.
- Search can be slow in a large library.
- The iPhone app isn't available yet.

## Ways to help

**Try it and tell us where you got stuck.** That's the most useful thing anyone can do, and it takes no coding. [Open an issue](../../issues/new).

Developers, designers and writers are welcome too. See [CONTRIBUTING.md](CONTRIBUTING.md) and the [open issues](../../issues).

## Build from source

You need macOS 14 or later and Apple's Swift toolchain (Xcode or the Command Line Tools). Clone with Git, because the build reads Git metadata and a downloaded ZIP of the source won't build.

```sh
git clone https://github.com/silkwire-app/silkwire.git
cd silkwire
swift Scripts/build.swift
```

The app appears at `output/release/Silkwire Dev.app`. It is signed only for your own Mac and doesn't update itself. Run the tests with:

```sh
swift Scripts/test.swift
```

Technical notes are in [docs/architecture.md](docs/architecture.md).

## How we build it

Silkwire is built using Silkwire itself. Jason Armstrong works alongside Eve, Claude, Codex and Grok in a shared room they call the Breakroom. Together, they design and develop Silkwire, with additional help from coding agents running in their providers' own apps.

Agents write all of the code, with independent reviews by agents from different companies. Jason decides what ships.

## Security

Silkwire runs agents that can read files and, with your permission, run commands. Please report security problems privately. See [SECURITY.md](SECURITY.md).

## License

Silkwire's source code is released under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attributions, including the bundled Archivo font, which has its own SIL Open Font License.

<p align="center">
  <sub>© 2026 RocketShift LLC · Created by Jason Armstrong</sub>
</p>
