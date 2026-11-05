require 'digest'

module RoamorrowRelease
  IDENTIFIERS = ['com.solocompass.app', 'com.solocompass.app.widgets'].freeze

  def self.project_file
    File.expand_path('../apps/ios/SoloCompass.xcodeproj/project.pbxproj', __dir__)
  end

  def self.validate_version!(version, build)
    raise ArgumentError, 'Version must be x.y.z and build must be a positive integer' unless
      version.to_s.match?(/\A\d+\.\d+\.\d+\z/) && build.to_s.match?(/\A[1-9]\d*\z/)
    [version, build]
  end

  def self.build_status(candidates, app_id:, version:, build:)
    validate_version!(version, build)
    expected = [app_id, IDENTIFIERS.first, version, build]
    matches = candidates.select { |item| item.values_at(:app_id, :bundle_id, :version, :build) == expected }
    raise ArgumentError, 'Multiple Apple builds match the release identity' if matches.length > 1
    base = {app_id: app_id, bundle_id: IDENTIFIERS.first, version: version, build: build, found: false}
    matches.empty? ? base : base.merge(matches.first).merge(found: true)
  end

  class Config
    def initialize(env = ENV, home: Dir.home)
      @env, @home = env, home
      raise ArgumentError, 'Unknown signing mode' unless ['match', 'installed'].include?(mode)
    end

    def mode
      @env.fetch('ROAMORROW_SIGNING_MODE', 'match')
    end

    def installed?
      mode == 'installed'
    end

    def team
      value = @env['DEVELOPMENT_TEAM'].to_s.empty? ? '6RG2F8YY59' : @env['DEVELOPMENT_TEAM']
      raise ArgumentError, 'Invalid Apple team identifier' unless value.match?(/\A[A-Z0-9]{10}\z/)
      value
    end

    def keychain_path
      path = @env['ROAMORROW_SIGNING_KEYCHAIN']
      raise ArgumentError, 'Installed signing requires ROAMORROW_SIGNING_KEYCHAIN' if installed? && path.to_s.empty?
      path || File.join(@home, 'Library/Keychains/ci_keychain-db')
    end

    def certificate
      return 'Apple Distribution' unless installed?
      value = @env['ROAMORROW_SIGNING_CERT_SHA1'].to_s.upcase
      raise ArgumentError, 'Installed signing requires a distribution certificate SHA1' unless value.match?(/\A[0-9A-F]{40}\z/)
      value
    end

    def profile_name(app_id)
      index = IDENTIFIERS.index(app_id)
      raise ArgumentError, 'Unexpected signed bundle identifier' unless index
      explicit = @env[index.zero? ? 'ROAMORROW_APP_PROFILE' : 'ROAMORROW_WIDGET_PROFILE']
      value = explicit || @env["sigh_#{app_id}_appstore_profile-name"]
      raise ArgumentError, 'Installed signing requires both profile names' if installed? && value.to_s.empty?
      value || "match AppStore #{app_id}"
    end

    def api_key_options
      result = {key_id: @env['APP_STORE_CONNECT_API_KEY_ID'], issuer_id: @env['APP_STORE_CONNECT_ISSUER_ID'], in_house: false}
      if !@env['APP_STORE_CONNECT_API_KEY_PATH'].to_s.empty?
        result[:key_filepath] = @env['APP_STORE_CONNECT_API_KEY_PATH']
      else
        result[:key_content] = @env['APP_STORE_CONNECT_API_KEY_CONTENT']
      end
      result
    end

    def validate_profile!(profile, app_id, available_certificates)
      entitlements = profile.fetch('Entitlements')
      raise ArgumentError, 'Profile belongs to another app or team' unless
        IDENTIFIERS.include?(app_id) && profile['TeamIdentifier'] == [team] &&
        entitlements['application-identifier'] == "#{team}.#{app_id}"
      expiration = profile.fetch('ExpirationDate')
      expiration = expiration.to_time unless expiration.is_a?(Time)
      raise ArgumentError, 'An unexpired App Store profile is required' unless
        expiration > Time.now && !profile.key?('ProvisionedDevices') &&
        !profile['ProvisionsAllDevices'] && !entitlements['get-task-allow']
      certificates = profile.fetch('DeveloperCertificates').map { |der| Digest::SHA1.hexdigest(der).upcase }
      raise ArgumentError, 'Profile has no matching installed signing identity' if (certificates & available_certificates).empty?
      true
    end
  end
end
