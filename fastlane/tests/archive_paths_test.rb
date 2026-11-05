require 'open3'
require 'rbconfig'

root = File.expand_path('../..', __dir__)
probe = File.join(__dir__, 'support/archive_path_probe.rb')
failures = %w[default relative absolute].filter_map do |mode|
  output, status = Open3.capture2e(RbConfig.ruby, probe, root, mode)
  passed = status.success? && output.include?('"result": "PASS"')
  puts "#{mode} export path: #{passed ? 'PASS' : 'FAIL'}"
  output unless passed
end
abort failures.join("\n") unless failures.empty?
puts '3 archive export path checks passed'
