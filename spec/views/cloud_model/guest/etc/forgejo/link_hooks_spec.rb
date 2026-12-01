require 'spec_helper'
require 'open3'

# link-hooks.sh runs here for real on a fake data directory: per repository
# for Forgejo < 16, globally (and cleaning up the per-repository links) once
# Forgejo >= 16 has created its central hooks directory.
RSpec.describe 'cloud_model/guest/etc/forgejo/link-hooks.sh', type: :view do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  let(:hook) { "#{@dir}/etc/secrets" }
  let(:repos) { "#{@dir}/forgejo-repositories" }
  let(:central) { "#{@dir}/home/hooks/pre-receive.d" }

  def repo name, hooks_dir: true
    path = "#{repos}/org/#{name}.git"
    FileUtils.mkdir_p(hooks_dir ? "#{path}/hooks/pre-receive.d" : path)
    path
  end

  def run_script
    render template: 'cloud_model/guest/etc/forgejo/link-hooks_sh', locals: { model: nil, guest: nil }
    File.write "#{@dir}/link-hooks.sh", rendered
    out, status = Open3.capture2e({ 'REPO_ROOT' => repos, 'GIT_HOME' => "#{@dir}/home", 'HOOK' => hook }, 'bash', "#{@dir}/link-hooks.sh")
    expect(status.success?).to be true
    out
  end

  it 'links the hook into every repository before Forgejo 16' do
    old = repo 'old'
    repo 'bare', hooks_dir: false
    expect(run_script).to include 'linked into 1 repositories'
    expect(File.readlink("#{old}/hooks/pre-receive.d/00-secrets")).to eq hook
    expect(run_script).to eq ''
  end

  it 'links the hook globally from Forgejo 16 on and removes the per-repository links' do
    old = repo 'old'
    File.symlink hook, "#{old}/hooks/pre-receive.d/00-secrets"
    File.write "#{old}/hooks/pre-receive.d/other", "#!/bin/sh\n"
    repo 'new', hooks_dir: false
    FileUtils.mkdir_p central

    out = run_script
    expect(out).to include "linked for all repositories (#{central})", 'removed from 1 repositories'
    expect(File.readlink("#{central}/00-secrets")).to eq hook
    expect(File.symlink?("#{old}/hooks/pre-receive.d/00-secrets")).to be false
    expect(File.exist?("#{old}/hooks/pre-receive.d/other")).to be true
    expect(run_script).to eq ''
  end
end
