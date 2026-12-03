#!/bin/sh
# Downloads LatinOCRResources.bundle, the text-recognition model ML Kit needs on iOS.
# Swift Package Manager cannot copy it into the app by itself (see the google_mlkit_text_recognition README).
# Then add it to the Xcode project:  gem install xcodeproj && ruby ios/add_mlkit_bundle.rb
set -e
VERSION=9.0.3
cd "$(dirname "$0")"
mkdir -p MLKitBundles
curl -fL -o MLKitBundles/LatinOCRResources.bundle.zip \
  "https://github.com/d-date/google-mlkit-swiftpm/releases/download/${VERSION}/LatinOCRResources.bundle.zip"
(cd MLKitBundles && rm -rf LatinOCRResources.bundle && unzip -q LatinOCRResources.bundle.zip && rm LatinOCRResources.bundle.zip)
echo "Done: ios/MLKitBundles/LatinOCRResources.bundle"
