#!/usr/bin/env ruby
# Offline behavior regression: load the repository Fastfile in a temporary copy,
# execute its real archive_beta -> build_release_archive lanes, and replace only
# external signing/build actions. Fastlane retains its real action/sh directories.
# Usage: bundle exec ruby fastlane/tests/support/archive_path_probe.rb /path/to/repo [default|relative|absolute]
require 'tmpdir'
require 'fileutils'
require 'json'
require 'zip'
require 'fastlane'

source_root = File.expand_path(ARGV.fetch(0))
mode = ARGV.fetch(1, 'default')
abort 'Mode must be default, relative, or absolute' unless %w[default relative absolute].include?(mode)

ENV['FASTLANE_SKIP_UPDATE_CHECK'] = '1'
ENV['FASTLANE_OPT_OUT_USAGE'] = '1'
ENV['FASTLANE_SKIP_DOCS'] = '1'
ENV['FASTLANE_HIDE_CHANGELOG'] = '1'
ENV.delete('FASTLANE_TEST') # Runner must preserve its production action cwd.
ENV['ROAMORROW_SIGNING_MODE'] = 'match'
ENV['RELEASE_SOURCE_REVISION'] = 'a' * 40
ENV.delete('ROAMORROW_OUTPUT_DIR')

# This action runs through the REAL Fastlane Runner (which enters repo root).
# It creates only a synthetic IPA; it never invokes Xcode, signing, or Apple.
class ProbeBuildAppAction < Fastlane::Action
  class << self
    attr_accessor :observed
  end
  def self.available_options; [:fixture_legacy_options]; end
  def self.is_supported?(_platform); true; end
  def self.description; 'Offline synthetic archive fixture'; end
  def self.run(options)
    raise 'Build action did not run at repository root' unless File.directory?('fastlane')
    revision = options.fetch(:xcargs)[/ROAMORROW_SOURCE_REVISION=([0-9a-f]{40})/, 1]
    raise 'Source revision was not propagated into the build' unless revision == 'a' * 40
    raise 'First-party auth was not propagated into the build' unless options.fetch(:xcargs).include?('ROAMORROW_FIRST_PARTY_AUTH=true')
    directory = File.expand_path(options.fetch(:output_directory))
    FileUtils.mkdir_p(directory)
    ipa = File.join(directory, options.fetch(:output_name))
    info = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0"><dict>
      <key>CFBundleExecutable</key><string>SoloCompass</string>
      <key>CFBundleIdentifier</key><string>com.solocompass.app</string>
      <key>CFBundleShortVersionString</key><string>0.1.333</string>
      <key>CFBundleVersion</key><string>1789</string>
      <key>RoamorrowSourceRevision</key><string>#{revision}</string>
      <key>RoamorrowFirstPartyAuth</key><string>true</string>
      </dict></plist>
    XML
    Zip::File.open(ipa, create: true) do |zip|
      zip.get_output_stream('Payload/SoloCompass.app/Info.plist') { |output| output.write(info) }
      zip.get_output_stream('Payload/SoloCompass.app/SoloCompass') do |output|
        output.write('https://api.example.test')
      end
    end
    self.observed = { build_cwd: Dir.pwd, ipa: ipa, output_directory: directory }
    ipa
  end
end

Dir.mktmpdir('roamorrow-fastlane-path-') do |temporary_root|
  %w[fastlane/Fastfile fastlane/release_config.rb scripts/travel-backend/archive_receipt.py].each do |relative|
    destination = File.join(temporary_root, relative)
    FileUtils.mkdir_p(File.dirname(destination))
    FileUtils.cp(File.join(source_root, relative), destination)
  end
  File.write(File.join(temporary_root, '.env'), <<~ENVFILE)
    SOLO_FIRST_PARTY_AUTH=true
    SOLO_HARNESS_BASE_URL=https://api.example.test
  ENVFILE
  File.write(File.join(temporary_root, 'scripts/travel-backend/probe.py'), <<~PYTHON)
    def run_probe(origin, revision, first_party_auth=False):
        assert origin == 'https://api.example.test'
        assert revision == 'a' * 40
        assert first_party_auth
        return {'ready': True, 'sourceRevision': revision}
  PYTHON
  ENV['ROAMORROW_OUTPUT_DIR'] = 'relative export' if mode == 'relative'
  ENV['ROAMORROW_OUTPUT_DIR'] = File.join(temporary_root, 'absolute export') if mode == 'absolute'

  Dir.chdir(temporary_root) do
    Fastlane.load_actions
    fastfile = Fastlane::FastFile.new(File.join(temporary_root, 'fastlane/Fastfile'))
    # Shadow version/signing side effects, while keeping the real archive lanes.
    %i[increment_build apply_manual_signing validate_installed_signing create_keychain match].each do |name|
      fastfile.define_singleton_method(name) { |*_, **_| nil }
    end
    %i[api_key upload_to_testflight upload_to_app_store].each do |name|
      fastfile.define_singleton_method(name) { |*_, **_| raise "Unexpected Apple operation: #{name}" }
    end
    fastfile.runner.define_singleton_method(:execute_action) do |name, _action, arguments, **keywords|
      raise "Unexpected external Fastlane action: #{name}" unless name == :build_app
      super(name, ProbeBuildAppAction, arguments, **keywords)
    end
    original_sh = fastfile.method(:sh)
    verification_calls = []
    fastfile.define_singleton_method(:sh) do |*command, **keywords, &block|
      expected = File.join(temporary_root, 'scripts/travel-backend/archive_receipt.py')
      raise "Unexpected shell command: #{command.first}" unless command[0] == 'python3' && command[1] == expected
      verification_calls << { cwd: Dir.pwd, command: command }
      original_sh.call(*command, **keywords, &block)
    end
    fastfile.runner.execute(:archive_beta, :ios)
    raise 'Config preflight missing' unless verification_calls.first.fetch(:command).include?('--check-backend')
    raise 'Expected config and executable verification' unless verification_calls.length == 2
    record_path = File.join(ProbeBuildAppAction.observed.fetch(:output_directory), 'testflight-archive-receipt.json')
    record = JSON.parse(File.read(record_path))
    raise 'Wrong archived source revision' unless record.fetch('sourceRevision') == 'a' * 40
    raise 'First-party executable configuration was not verified' unless
      record.fetch('publicBackendOrigin') == 'https://api.example.test' && record.fetch('supabaseConfigurationPresent') == false
    puts JSON.pretty_generate({ mode: mode, build: ProbeBuildAppAction.observed,
      verification: verification_calls.last, receipt: record_path, result: 'PASS' })
  end
end
