# Development commands that work with the Command Line Tools alone (no Xcode). See scripts/dev.sh.
# DATA=<folder> runs the app on that folder instead of ~/Library/Application Support/Tavo.

.PHONY: help build release run watch test clean

help:
	@echo "make run    build the app and open it"
	@echo "make watch  open it, then rebuild and reopen on every saved change"
	@echo "make test   TavoKit tests, then the app tests"
	@echo "make build  build build/Tavo.app without opening it"
	@echo "make release  optimized app for daily use in build/release/Tavo.app"
	@echo "make clean  remove build/"
	@echo "Add DATA=<folder> to run on a separate data folder, e.g. make watch DATA=build/data"

build:
	@scripts/dev.sh build

release:
	@scripts/dev.sh release

run:
	@scripts/dev.sh run

watch:
	@scripts/dev.sh watch

test:
	@scripts/dev.sh test

clean:
	rm -rf build
