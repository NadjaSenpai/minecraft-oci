# Go 1.22+ が必要。バイナリはリポジトリにコミットしない (.gitignore 済み)。
BIN := minecraft-dashboard
GOFLAGS_BUILD := -trimpath -ldflags "-s -w"

.PHONY: build build-arm64 test vet clean

build:
	go build $(GOFLAGS_BUILD) -o $(BIN) .

# OCI Ampere (ARM64) 向け。手元でビルドして scp する。
build-arm64:
	CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build $(GOFLAGS_BUILD) -o $(BIN) .

test:
	go test ./...

vet:
	go vet ./...

clean:
	rm -f $(BIN)
