require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'

class DeployTest < Minitest::Test
  def test_only_a_complete_upload_runs_the_installer_and_staging_is_temporary
    Dir.mktmpdir do |dir|
      %w[scripts root htdocs po].each { |name| Dir.mkdir(File.join(dir, name)) }
      %w[LICENSE NOTICE].each { |name| File.write(File.join(dir, name), name) }
      FileUtils.cp(File.expand_path('../scripts/deploy.sh', __dir__), File.join(dir, 'scripts'))
      File.write(File.join(dir, 'scripts/install-router.sh'), 'echo "$0" > "$TMPDIR/installed"')
      ssh = File.join(dir, 'ssh')
      File.write(ssh, <<~'SH')
        #!/bin/sh
        test "$1" = router || exit 1
        if [ "$BROKEN" = 1 ]; then exec </dev/null; fi
        exec sh -c "$2"
      SH
      File.chmod(0o755, ssh)
      env = {'PATH'=>"#{dir}:#{ENV['PATH']}", 'TMPDIR'=>dir}
      marker = File.join(dir, 'installed')
      %w[0 1].each do |broken|
        _, err, status = Open3.capture3(env.merge('BROKEN'=>broken), 'sh', File.join(dir, 'scripts/deploy.sh'), 'router')
        assert_equal broken == '0', status.success?, err
        assert_equal broken == '0', File.exist?(marker)
        next unless File.exist?(marker)
        refute File.exist?(File.read(marker).strip)
        File.unlink(marker)
      end
    end
  end
end
