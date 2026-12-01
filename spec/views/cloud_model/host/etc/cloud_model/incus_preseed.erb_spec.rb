require 'spec_helper'

describe "cloud_model/host/etc/cloud_model/incus_preseed", type: :view do
  it 'defines the guests pool, the extra zpools, lxdbr0 and the default profile' do
    host = Factory.build :host, virtualizer: 'incus', os_version: 'debian-13', private_network_attributes: {ip: '10.42.23.1', subnet: 25}
    host.extra_zpools.new name: 'data', init_string: 'mirror sde sdf'

    render template: subject, locals: {host: host}

    preseed = YAML.safe_load(rendered)
    expect(preseed['networks']).to eq [{
      'name' => 'lxdbr0', 'type' => 'bridge',
      'config' => {'ipv4.address' => "#{host.private_address}/25", 'ipv4.nat' => 'false', 'ipv6.address' => 'none'}
    }]
    expect(preseed['storage_pools']).to eq [
      {'name' => 'default', 'driver' => 'zfs', 'config' => {'source' => 'guests'}},
      {'name' => 'data', 'driver' => 'zfs', 'config' => {'source' => 'data'}}
    ]
    expect(preseed['profiles']).to eq [{
      'name' => 'default',
      'devices' => {
        'root' => {'type' => 'disk', 'path' => '/', 'pool' => 'default'},
        'eth0' => {'type' => 'nic', 'name' => 'eth0', 'network' => 'lxdbr0'}
      }
    }]
  end
end
