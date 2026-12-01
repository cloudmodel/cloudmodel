require 'spec_helper'

# The data volume is mounted over /var/lib/forgejo, so the directories the
# template creates there are not visible at run time: the drop-in creates
# the ones Forgejo expects (doctor fails without the log root) before the chown.
RSpec.describe 'cloud_model/guest/etc/systemd/system/forgejo.service.d/fix_perms.conf', type: :view do
  it 'creates log and data on the volume before handing it to the forgejo user' do
    render template: 'cloud_model/guest/etc/systemd/system/forgejo_service_d/fix_perms_conf'
    lines = rendered.lines.map(&:strip).grep(/\AExecStartPre=/)
    expect(lines).to eq [
      'ExecStartPre=/bin/mkdir -p /var/lib/forgejo/log /var/lib/forgejo/data',
      'ExecStartPre=/bin/chown -R forgejo:forgejo /var/lib/forgejo'
    ]
  end
end
