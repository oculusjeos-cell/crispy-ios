#!/bin/sh
# Xcode Cloud: the Xcode project is generated from project.yml (XcodeGen), not committed.
set -e
cd "$CI_PRIMARY_REPOSITORY_PATH"
brew install xcodegen
xcodegen generate
