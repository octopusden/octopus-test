# frozen_string_literal: true

# Run from the repository root. Read the actual caller ref so both a release tag
# and the SHA substituted by octopus-base consumer verification are exercised.
require 'yaml'
require 'json'
require 'tmpdir'
require 'fileutils'

def workflow(path)
  YAML.safe_load(File.read(path), aliases: true)
end

callers = %w[public hybrid].map do |flow|
  job = workflow(".github/workflows/release-gradle-#{flow}.yml").fetch('jobs').fetch('release')
  inputs = job.fetch('with')
  abort "#{flow}: expected immediate registration" unless inputs['flow-type'] == flow &&
    inputs['register-release-immediately'] == true && !inputs['dry-run'] && job['secrets'] == 'inherit'
  job.fetch('uses')
end
prefix = 'octopusden/octopus-base/.github/workflows/common-java-gradle-release.yml@'
abort 'Public and Hybrid must use the same release workflow' unless callers.uniq.size == 1 &&
  callers.first.start_with?(prefix)
ref = callers.first.delete_prefix(prefix)
abort 'Invalid octopus-base ref' unless ref.match?(%r{\A[\w./-]+\z})
if ARGV == ['--ref']
  puts ref
  exit
end

base = File.expand_path(ARGV.fetch(0))
jobs = workflow("#{base}/.github/workflows/common-java-gradle-release.yml").fetch('jobs')
build = 'prepare-build-publish-release'
tag = jobs.fetch('tag-and-release')
register = jobs.fetch('register-release-in-log')
abort 'Tag must follow a successful publication' unless jobs.key?(build) &&
  Array(tag['needs']).include?(build) && tag['if'] == '${{ !inputs.dry-run }}'
abort 'Registration must follow publication and tag creation' unless
  register.fetch('needs').sort == [build, 'tag-and-release'] &&
  register['if'] == 'inputs.register-release-immediately && !inputs.dry-run'
target = './.github/workflows/common-register-release.yml'
abort 'Expected one registration path' unless register['uses'] == target &&
  jobs.values.count { |job| job['uses'] == target } == 1 &&
  !File.exist?('.github/workflows/check-and-register.yml')
abort 'Unexpected registration inputs' unless register['secrets'] == 'inherit' && register['with'] == {
  'octopus-repository' => '${{ github.repository }}',
  'release-version' => '${{ needs.prepare-build-publish-release.outputs.build-version }}'
}

log = workflow("#{base}/.github/workflows/common-register-release.yml")
defaults = (log['on'] || log.fetch(true)).fetch('workflow_call').fetch('inputs')
steps = log.fetch('jobs').fetch('build').fetch('steps')
module_step = steps.find { |step| step['id'] == 'set-module-name' }
guard = steps.find { |step| step['id'] == 'already-registered' }
dispatch = steps.find { |step| step['name'] == 'Launch action using REST' }
abort 'Dispatch must respect the duplicate check' unless steps.index(guard) < steps.index(dispatch) &&
  dispatch['if'] == "${{ success() && steps.already-registered.outputs.registered != 'true' }}"

# Only expose local utilities and test doubles to the shell snippets. No runner
# credentials, real GitHub CLI or real curl are passed to these processes.
Dir.mktmpdir do |dir|
  File.symlink(base, "#{dir}/.octopus-base-helper")
  %w[bash jq grep base64 tr].each do |tool|
    paths = ENV.fetch('PATH').split(':').map { |p| File.join(p, tool) }
    File.symlink(paths.find { |p| File.executable?(p) } || abort("Missing #{tool}"), "#{dir}/#{tool}")
  end
  File.write("#{dir}/gh", <<~'SH')
    #!/bin/bash
    [[ "$1 $2" == "api repos/octopusden/octopus-release-log/contents/octopus-test.txt" ]] || exit 1
    printf '%s\n' "$LOG_VERSION" | base64
  SH
  File.write("#{dir}/curl", <<~'SH')
    #!/bin/bash
    set -eu
    [[ " $* " == *" -X POST "* && " $* " == *" https://api.github.com/repos/octopusden/octopus-release-log/dispatches "* ]]
    while [[ "$1" != -d ]]; do shift; done
    jq -ce . <<< "$2" >> requests
  SH
  FileUtils.chmod(0o755, ["#{dir}/gh", "#{dir}/curl"])
  env = {
    'PATH' => dir, 'GITHUB_OUTPUT' => "#{dir}/output",
    'GITHUB_ENV' => "#{dir}/env", 'OCTOPUS_REPOSITORY' => 'octopusden/octopus-test', 'RELEASE_VERSION' => '1.2.3',
    'RELEASE_LOG_REPOSITORY' => defaults.fetch('release-log-repository').fetch('default'),
    'GITHUB_API_VERSION' => defaults.fetch('github-api-version').fetch('default'), 'OCTOPUS_GITHUB_TOKEN' => 'dummy', 'GH_TOKEN' => 'dummy'
  }
  run = lambda do |step|
    abort step.fetch('name') unless system(env, "#{dir}/bash", '-e', '-c', step.fetch('run'),
                                         chdir: dir, unsetenv_others: true)
  end
  run.call(module_step)
  key, value = File.read(env['GITHUB_ENV']).strip.split('=', 2)
  abort 'Wrong release module' unless key == 'OCTOPUS_MODULE_NAME' && value == 'octopus-test'
  env[key] = value

  # First register a missing version, then simulate the log reflecting it.
  { '11.2.3' => 'false', '1.2.3' => 'true' }.each do |version, expected|
    env['LOG_VERSION'] = version
    File.write(env['GITHUB_OUTPUT'], '')
    run.call(guard)
    result = File.read(env['GITHUB_OUTPUT']).strip
    abort "Unexpected lookup: #{result}" unless result == "registered=#{expected}"
    run.call(dispatch) if result == 'registered=false'
  end
  requests = File.readlines("#{dir}/requests").map { |line| JSON.parse(line) }
  abort 'Expected one registration for the published version' unless requests == [{
    'event_type' => 'register-release',
    'client_payload' => { 'octopus-module-name' => 'octopus-test', 'release-version' => '1.2.3' }
  }]
end
puts 'Registration dependencies, dispatch and duplicate guard passed.'
