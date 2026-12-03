# Adds ios/MLKitBundles/LatinOCRResources.bundle to the Runner target's "Copy Bundle Resources",
# the step the google_mlkit_text_recognition README asks you to do by hand in Xcode.
# Run after download_mlkit_bundles.sh:   gem install xcodeproj && ruby ios/add_mlkit_bundle.rb
# Safe to run more than once.
require 'xcodeproj'

ios_dir = __dir__
bundle = File.join(ios_dir, 'MLKitBundles', 'LatinOCRResources.bundle')
abort "Missing #{bundle}: run ios/download_mlkit_bundles.sh first." unless File.directory?(bundle)

project = Xcodeproj::Project.open(File.join(ios_dir, 'Runner.xcodeproj'))
target = project.targets.find { |t| t.name == 'Runner' } or abort 'Runner target not found.'

group = project.main_group.children.find { |c| c.display_name == 'MLKitBundles' } ||
        project.main_group.new_group('MLKitBundles', 'MLKitBundles')
ref = group.files.find { |f| f.path == 'LatinOCRResources.bundle' } ||
      group.new_reference('LatinOCRResources.bundle')

if target.resources_build_phase.files_references.include?(ref)
  puts 'LatinOCRResources.bundle is already in Copy Bundle Resources.'
else
  target.resources_build_phase.add_file_reference(ref, true)
  project.save
  puts 'Added LatinOCRResources.bundle to Runner > Copy Bundle Resources.'
end
