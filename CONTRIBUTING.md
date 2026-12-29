# Contributing

Thanks for helping.

1. **Open an issue first** for anything bigger than a small fix.
2. **The service uses only Go's standard library.** Please keep it so: fewer parts, less to trust.
3. **A change to sign-in, pairing, guests or signing needs a test** that fails without it.
4. **Never commit** keys, pairing codes, `config.json`, `Local.xcconfig` or a picture of a real computer. Use the demo for screenshots.

```bash
cd agent && gofmt -l . && go vet ./... && GOOS=linux go vet ./... && go test -race ./...
mac/build.sh
tools/demo.sh
```

Sign your commits (`git commit -s`): it certifies the [Developer Certificate of Origin](https://developercertificate.org/). Contributions are accepted under Apache-2.0. We follow the [Contributor Covenant 2.1](https://www.contributor-covenant.org/version/2/1/code_of_conduct/).
