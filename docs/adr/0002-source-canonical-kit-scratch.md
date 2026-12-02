# Source is canonical; PiDurableKit's storage is scratch

PiDurableKit already stores every conversation entry in SQLite, so the obvious design would be to make its entries Source and sync them. We chose instead to keep Source in tables of its own, in the same per-device SQLite file. Source is the only record that syncs. The kit's conversation is this device's working state: it is never synced, and it can be rebuilt from Source at any time. Before each Turn, a device feeds the kit any Source entries it hasn't seen yet. When you Forget something, each device deletes its kit conversation rows and starts a fresh conversation from the redacted Source.

The kit's entries cannot be changed once written, which clashes with Redaction. Its ids are numbers minted per device, so they cannot order entries written on two devices. And its schema migrates with each kit release, which would make every kit upgrade a change to our sync format.

## Considered Options

- **Source is kit entries**: rejected, because of the three clashes above: entries that cannot be changed, ids minted per device, and a sync format that moves with kit releases.
- **Kit runs on Source through `CustomStorage`**: rejected, because there is a large conformance surface to build and keep up with kit releases, for little gain over a working state that can be rebuilt.
