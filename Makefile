DERIVED   := build/DerivedData
MAC_APP   := $(DERIVED)/Build/Products/Debug/Caffeinate.app

.PHONY: generate test test-ios test-relay test-cloudflare check-release test-agent check-distribution build-mac build-ios run-mac open clean
.PHONY: package-mac sign-mac check-signing notarize-mac resume-notarization check-archive test-packaging check-hardware preview-mac preview-ios-icons
.PHONY: deploy-worker deploy-worker-dry-run
.PHONY: version bump-build bump-patch bump-minor bump-major package-unsigned
.PHONY: test-go test-go-interop test-worker test-worker-interop

version:
	@python3 -IB scripts/version.py

bump-build bump-patch bump-minor bump-major:
	python3 -IB scripts/version.py --bump $(@:bump-%=%)

package-unsigned: check-release
	@tag=$$(python3 -IB scripts/version.py --tag) && \
	build=$$(python3 -IB scripts/version.py --build) && \
	python3 -IB scripts/package_unsigned.py --version "$${tag#v}" --build "$$build" --output dist/github

generate:
	xcodegen generate

test:
	cd Packages/CaffeinateCore && swift test

test-ios: generate
	./scripts/test-ios.sh

preview-ios-icons: generate
	./scripts/test-ios.sh --icons

test-relay: test-go
	$(MAKE) test-go-interop

test-go:
	cd Services/relay && go vet ./... && go test -race -timeout 90s ./...

test-go-interop:
	sh scripts/test-relay-interop.sh go

test-cloudflare: test-worker
	$(MAKE) test-worker-interop

test-worker:
	cd Services/relay-cloudflare && npm ci --no-audit --no-fund && npm run check && npm test && \
		npm run build && ./node_modules/.bin/cf deploy --prebuilt --mode production --dry-run && \
		npm run build -- --mode alerts && ./node_modules/.bin/cf deploy --prebuilt --mode alerts --dry-run && \
		CAFFEINATE_HOSTED_DOMAIN=relay.example npm run build -- --mode hosted-alerts && \
		CAFFEINATE_HOSTED_DOMAIN=relay.example ./node_modules/.bin/cf deploy --prebuilt --mode hosted-alerts --dry-run && \
		node scripts/hibernate.mjs

test-worker-interop:
	sh scripts/test-relay-interop.sh worker

# Only this explicit target starts the interactive deployment flow.
deploy-worker:
	cd Services/relay-cloudflare && node scripts/deploy.mjs

deploy-worker-dry-run:
	cd Services/relay-cloudflare && node scripts/deploy.mjs --dry-run

check-release: generate
	./scripts/check-release.sh

# Local signed job under a random name. Requires a logged-in Aqua session.
test-agent: build-mac
	./scripts/check-launch-agent.sh

# Pass APP=/path/to/Developer-ID-signed/Caffeinate.app to check an export.
APP ?= build/ReleaseCheck/Build/Products/Release/Caffeinate.app
check-distribution:
	./scripts/check-service-bundle.sh --distribution "$(APP)"

# Local build never signs with Developer ID or contacts Apple's notary service.
package-mac: check-release
	/usr/bin/python3 -I scripts/mac_release.py local

check-signing:
	@/usr/bin/python3 -I scripts/mac_release.py check-signing

sign-mac: check-signing check-release
	/usr/bin/python3 -I scripts/mac_release.py sign

# Only this explicit target uploads the archive to Apple.
notarize-mac:
	/usr/bin/python3 -I scripts/mac_release.py submit

resume-notarization:
	/usr/bin/python3 -I scripts/mac_release.py resume

check-archive:
	@./scripts/check-mac-archive.sh --release "$$ZIP"

test-packaging:
	/usr/bin/python3 -IB -m unittest discover -s Tests/MacReleaseTests -v
	/usr/bin/python3 -IB Tests/MacArchiveProbe/check.py

preview-mac: build-mac
	./scripts/preview-mac.sh

check-hardware:
	@./scripts/check-hardware.sh $(if $(WATCH_SECONDS),--seconds "$$WATCH_SECONDS")

build-mac: generate
	xcodebuild -project Caffeinate.xcodeproj \
		-scheme CaffeinateMac \
		-configuration Debug \
		-derivedDataPath $(DERIVED) \
		-destination "platform=macOS,arch=arm64" \
		CODE_SIGN_IDENTITY="-" \
		CODE_SIGNING_REQUIRED=NO \
		CODE_SIGNING_ALLOWED=YES \
		build

build-ios: generate
	xcodebuild -project Caffeinate.xcodeproj \
		-scheme CaffeinateiOS \
		-configuration Debug \
		-derivedDataPath $(DERIVED) \
		-destination "generic/platform=iOS Simulator" \
		CODE_SIGNING_ALLOWED=NO \
		build

run-mac: build-mac
	open "$(MAC_APP)" --args --show-window

open: generate
	open Caffeinate.xcodeproj

clean:
	rm -rf build Packages/CaffeinateCore/.build

.PHONY: test-mac
test-mac: generate
	xcodebuild -project Caffeinate.xcodeproj \
		-scheme CaffeinateMacTests \
		-configuration Debug \
		-derivedDataPath $(DERIVED) \
		-destination "platform=macOS,arch=arm64" \
		CODE_SIGN_IDENTITY="-" test
