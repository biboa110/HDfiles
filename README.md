**English** | [简体中文](README.zh-CN.md)

# HD Files

An experimental iOS file manager built on the **hotd0g** proof of concept.

It reads and writes parts of `/private/var/mobile`, and can browse a folder the
user picks in the system file picker with its security scope. **Writes are not
persistent**: files owned by a system process (for example SpringBoard's state
files) are rewritten by their owner, so an edit can revert even after a
successful, read-back-verified write. Making those writes stick needs more
research. This is a developer sandbox, **not a tool for ordinary users**.

## Building the IPA

```sh
./build.sh
# → HDFiles.ipa (unsigned)

./tools/sign-ipa.sh --ipa HDFiles.ipa \
    --p12 distribution.p12 --password "$P12_PASSWORD" \
    --profile profile.mobileprovision \
    --out HDFiles-signed.ipa
# → HDFiles-signed.ipa (installable)
```

The signature needs a paid Apple Developer team whose profile carries
`com.apple.developer.siri`, and a device on iOS 16 or newer.

## Acknowledgments

- [lostfnm/hotd0g](https://github.com/lostfnm/hotd0g)
- [kolbicz/WQFiles](https://github.com/kolbicz/WQFiles)

## License

GPL-3.0-or-later.
