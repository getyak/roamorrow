require 'minitest/autorun'
require 'tmpdir'
require 'digest'
require_relative '../release_config'

class ReleaseConfigTest < Minitest::Test
  def config(env = {})
    RoamorrowRelease::Config.new(env, home: '/Users/release-owner')
  end

  def profile
    { 'TeamIdentifier' => ['6RG2F8YY59'], 'Entitlements' => {
      'application-identifier' => '6RG2F8YY59.com.solocompass.app', 'get-task-allow' => false
    }, 'ExpirationDate' => Time.now + 3600, 'DeveloperCertificates' => ['certificate'] }
  end

  def test_generated_project_can_be_read_outside_repository_working_directory
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        assert_includes File.read(RoamorrowRelease.project_file), 'MARKETING_VERSION'
      end
    end
  end

  def test_ci_keychain_follows_current_home
    assert_equal '/Users/release-owner/Library/Keychains/ci_keychain-db', config.keychain_path
  end

  def test_explicit_private_key_file_wins_over_inline_content
    c = config('APP_STORE_CONNECT_API_KEY_PATH' => '/private/AuthKey.p8',
      'APP_STORE_CONNECT_API_KEY_CONTENT' => 'do not use')
    assert_equal '/private/AuthKey.p8', c.api_key_options[:key_filepath]
    refute c.api_key_options.key?(:key_content)
  end

  def test_installed_mode_requires_explicit_keychain_and_certificate
    assert_raises(ArgumentError) { config('ROAMORROW_SIGNING_MODE' => 'installed').keychain_path }
    assert_raises(ArgumentError) { config('ROAMORROW_SIGNING_MODE' => 'unknown') }
  end

  def test_app_and_widget_use_separate_profile_names
    c = config('ROAMORROW_APP_PROFILE' => 'Roamorrow App', 'ROAMORROW_WIDGET_PROFILE' => 'Roamorrow Widget')
    assert_equal 'Roamorrow App', c.profile_name('com.solocompass.app')
    assert_equal 'Roamorrow Widget', c.profile_name('com.solocompass.app.widgets')
    assert_raises(ArgumentError) { c.profile_name('com.other.app') }
  end

  def test_profile_requires_correct_app_team_and_available_certificate
    c = config
    fingerprint = Digest::SHA1.hexdigest('certificate').upcase
    assert c.validate_profile!(profile, 'com.solocompass.app', [fingerprint])
    assert_raises(ArgumentError) { c.validate_profile!(profile, 'com.solocompass.app.widgets', [fingerprint]) }
    assert_raises(ArgumentError) { c.validate_profile!(profile.merge('TeamIdentifier' => ['OTHER']), 'com.solocompass.app', [fingerprint]) }
    assert_raises(ArgumentError) { c.validate_profile!(profile, 'com.solocompass.app', ['0' * 40]) }
  end

  def test_profile_rejects_expiry_development_and_enterprise
    c = config
    fingerprints = [Digest::SHA1.hexdigest('certificate').upcase]
    [profile.merge('ExpirationDate' => Time.now - 1), profile.merge('ProvisionedDevices' => ['device']),
      profile.merge('ProvisionsAllDevices' => true), profile.merge('Entitlements' => profile['Entitlements'].merge('get-task-allow' => true))].each do |p|
      assert_raises(ArgumentError) { c.validate_profile!(p, 'com.solocompass.app', fingerprints) }
    end
  end

  def test_status_requires_exact_app_version_and_build_without_latest_fallback
    expected = {app_id: '6766460734', version: '0.1.333', build: '1789'}
    valid = {app_id: '6766460734', bundle_id: 'com.solocompass.app', version: '0.1.333',
      build: '1789', apple_build_id: 'exact-build', processing_state: 'VALID', internal_build_state: 'IN_BETA_TESTING'}
    candidates = [valid.merge(app_id: 'another-app'), valid.merge(version: '0.1.334'), valid.merge(build: '1790')]
    refute RoamorrowRelease.build_status(candidates, **expected)[:found]
    status = RoamorrowRelease.build_status(candidates + [valid], **expected)
    assert status[:found]
    assert_equal 'exact-build', status[:apple_build_id]
    assert_raises(ArgumentError) { RoamorrowRelease.build_status([valid, valid], **expected) }
  end

  def test_version_and_build_are_validated_before_mutating_project
    assert_equal ['0.1.333', '1790'], RoamorrowRelease.validate_version!('0.1.333', '1790')
    assert_raises(ArgumentError) { RoamorrowRelease.validate_version!('v0.1.333', '1790') }
    assert_raises(ArgumentError) { RoamorrowRelease.validate_version!('0.1.333', '0; echo unsafe') }
  end
end
