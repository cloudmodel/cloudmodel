require 'spec_helper'

describe "cloud_model/host/etc/modprobe_d/zfs", type: :view do
  it 'caps the ZFS ARC at the host limit' do
    host = CloudModel::Host.new
    allow(host).to receive(:effective_zfs_arc_max).and_return 17179869184

    render template: subject, locals: {host: host}

    expect(rendered).to include "options zfs zfs_arc_max=17179869184\n"
  end

  it 'renders no option without a limit' do
    host = CloudModel::Host.new
    allow(host).to receive(:effective_zfs_arc_max).and_return nil

    render template: subject, locals: {host: host}

    expect(rendered).not_to include 'options zfs'
  end
end
