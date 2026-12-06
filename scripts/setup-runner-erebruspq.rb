#!/usr/bin/env ruby
# Links Frameworks/Erebruspq.xcframework (scripts/build-erebruspq-apple.sh)
# into the Runner target of the iOS and macOS projects. Runner seals the
# WireGuard PSK (SealPSK) before registering the peer; libbox stays in the
# ErebrusTunnel extension only. gomobile frameworks are static, so this links
# and does not embed. Safe to rerun.
#
# Usage: ./scripts/setup-runner-erebruspq.rb [ios|macos|all]
require 'xcodeproj'

ROOT = File.expand_path('..', __dir__)
FRAMEWORK_PATH = 'Frameworks/Erebruspq.xcframework'

def link(platform)
  project_path = File.join(ROOT, platform, 'Runner.xcodeproj')
  project = Xcodeproj::Project.open(project_path)
  runner = project.targets.find { |t| t.name == 'Runner' }
  abort("#{platform}: Runner target not found") unless runner

  group = project.main_group['NativeFrameworks'] ||
          project.main_group.groups.find { |g| g.display_name == 'NativeFrameworks' } ||
          project.main_group.new_group('NativeFrameworks')
  ref = group.files.find { |f| f.path.to_s.include?('Erebruspq.xcframework') }
  unless ref
    ref = group.new_file(FRAMEWORK_PATH)
    ref.source_tree = 'SOURCE_ROOT'
    ref.path = FRAMEWORK_PATH
    ref.name = 'Erebruspq.xcframework'
    ref.last_known_file_type = 'wrapper.xcframework'
  end

  unless runner.frameworks_build_phase.files_references.include?(ref)
    runner.frameworks_build_phase.add_file_reference(ref)
  end

  runner.build_configurations.each do |config|
    paths = Array(config.build_settings['FRAMEWORK_SEARCH_PATHS'] || ['$(inherited)'])
    paths = ['$(inherited)'] + paths unless paths.include?('$(inherited)')
    paths << '$(PROJECT_DIR)/Frameworks' unless paths.include?('$(PROJECT_DIR)/Frameworks')
    config.build_settings['FRAMEWORK_SEARCH_PATHS'] = paths
  end

  project.save
  puts "✓ #{platform}: Runner links #{FRAMEWORK_PATH}"
end

which = ARGV[0] || 'all'
abort('usage: setup-runner-erebruspq.rb [ios|macos|all]') unless %w[ios macos all].include?(which)
link('ios') if %w[ios all].include?(which)
link('macos') if %w[macos all].include?(which)
