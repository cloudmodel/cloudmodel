# encoding: UTF-8

require 'spec_helper'

describe CloudModel::AccessLog do
  let(:agent) { 'Mozilla/5.0 (X11; Linux x86_64; rv:142.0) Gecko/20100101 Firefox/142.0' }

  describe 'self.parse' do
    it 'should read the glued format the guests have written so far' do
      requests = CloudModel::AccessLog.parse [
        %('203.0.113.7--[07/Dec/2026:14:38:34 +0000]"GET /product/?x=1 HTTP/2.0"''2001234"https://www.example.com/"''"#{agent}""-"'),
        %('2001:db8::1-someone@example.org[07/Dec/2026:14:38:35 +0000]"POST /missing HTTP/1.1"''4040"-"''"-""-"')
      ]

      expect(requests[0]).to eq 'ip' => '203.0.113.7', 'at' => Time.utc(2026, 12, 7, 14, 38, 34), 'method' => 'GET',
        'path' => '/product/', 'query' => 'x=1', 'status' => 200, 'bytes' => 1234, 'referer' => 'https://www.example.com/', 'ua' => agent
      expect(requests[1].values_at('ip', 'method', 'path', 'status', 'bytes', 'referer', 'ua')).to eq ['2001:db8::1', 'POST', '/missing', 404, 0, nil, nil]
    end

    it 'should read the combined format' do
      requests = CloudModel::AccessLog.parse [
        %(203.0.113.7 - - [07/Dec/2026:15:38:34 +0100] "GET /a?b=c HTTP/1.1" 304 0 "-" "#{agent}" "-")
      ]

      expect(requests.first.values_at('ip', 'at', 'path', 'query', 'status', 'ua')).to eq ['203.0.113.7', Time.utc(2026, 12, 7, 14, 38, 34), '/a', 'b=c', 304, agent]
    end

    it 'should skip what is no request' do
      expect(CloudModel::AccessLog.parse([
        "bytes \xFF", '',
        %('203.0.113.9--[07/Dec/2026:11:00:00 +0000]"\\x16\\x03"''4000"-"''"-""-"'),
        %('203.0.113.9--[never]"GET / HTTP/1.1"''2000"-"''"-""-"')
      ])).to eq []
    end
  end
end
