require 'ipaddr'

module CloudModel
  module AccessLog
    # Country of an address from MaxMind's country files (GeoIP.dat,
    # GeoIPv6.dat) as Debian's package geoip-database installs them. Looked up
    # in memory: no address leaves the machine. The file is a binary tree of
    # 3-byte pointers, one level per address bit; a pointer of COUNTRY_BEGIN
    # or more is a leaf (COUNTRY_BEGIN + index into COUNTRIES).
    class CountryDatabase
      PATH = '/usr/share/GeoIP'.freeze
      COUNTRY_BEGIN = 16_776_960
      EDITIONS = [1, 12].freeze # country, country v6
      COUNTRIES = %w(
        -- AP EU AD AE AF AG AI AL AM CW AO AQ AR AS AT AU AW AZ BA BB BD BE BF BG BH BI BJ BM BN BO
        BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CX CY CZ DE DJ DK DM DO
        DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR SX GA GB GD GE GF GH GI GL GM GN GP GQ GR GS GT
        GU GW GY HK HM HN HR HT HU ID IE IL IN IO IQ IR IS IT JM JO JP KE KG KH KI KM KN KP KR KW
        KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD MG MH MK ML MM MN MO MP MQ MR MS MT MU MV
        MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW
        PY QA RE RO RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR ST SV SY SZ TC TD TF TG TH
        TJ TK TM TN TO TL TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT RS ZA
        ZM ME ZW A1 A2 O1 AX GG IM JE BL MF BQ SS O1
      ).freeze

      # The files of the machine this runs on, nil without them
      def self.local
        v4 = File.join(PATH, 'GeoIP.dat')
        v6 = File.join(PATH, 'GeoIPv6.dat')
        new File.binread(v4), (File.binread(v6) if File.exist?(v6)) if File.exist?(v4)
      rescue ArgumentError, SystemCallError
        nil
      end

      # @param v4 [String] bytes of GeoIP.dat
      # @param v6 [String, nil] bytes of GeoIPv6.dat
      def initialize v4, v6 = nil
        @v4 = check v4
        @v6 = v6 && check(v6)
      end

      # @return [String, nil] e.g. "DE"; nil for an unknown address or one that is none
      def country ip
        addr = IPAddr.new ip.to_s
        addr = addr.native if addr.ipv4_mapped?
        data, bits = addr.ipv4? ? [@v4, 32] : [@v6, 128]
        return unless data

        number = addr.to_i
        node = 0
        (bits - 1).downto(0) do |bit|
          at = node * 6 + number[bit] * 3
          return if at + 3 > data.bytesize

          node = data.getbyte(at) | data.getbyte(at + 1) << 8 | data.getbyte(at + 2) << 16
          next if node < COUNTRY_BEGIN

          code = COUNTRIES[node - COUNTRY_BEGIN]
          return code == '--' ? nil : code
        end
        nil
      rescue IPAddr::Error
        nil
      end

      private

      # Country files end without a structure record; other editions (city,
      # ASN) announce themselves by 0xFFFFFF and a type byte near the end and
      # have another layout.
      def check data
        data = data.b
        tail = data.byteslice([data.bytesize - 23, 0].max, 23).to_s
        if (mark = tail.rindex("\xFF\xFF\xFF".b)) && (type = tail.getbyte(mark + 3))
          type -= 105 if type >= 106
          raise ArgumentError, "not a country file (edition #{type})" unless EDITIONS.include? type
        end
        raise ArgumentError, 'file too short' if data.bytesize < 6

        data
      end
    end
  end
end
