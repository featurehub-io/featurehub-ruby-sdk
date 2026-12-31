# frozen_string_literal: true

require "json"

RSpec.describe FeatureHub::Sdk::Impl::StrategyMatcher do
  let(:matcher) { FeatureHub::Sdk::Impl::MatcherRegistry.new }

  def equals(condition, vals, supplied_val, matches)
    json_data = JSON.parse('{"conditional": "EQUALS", "type": "type", "values": true}')
    json_data["conditional"] = condition
    json_data["type"] = @field_type
    json_data["values"] = vals

    rsa = FeatureHub::Sdk::Impl::RolloutStrategyAttribute.new(json_data)

    expect(matcher.find_matcher(rsa).match(supplied_val, rsa)).to eq(matches)
  end

  it "should match boolean strategies correctly" do
    @field_type = "BOOLEAN"

    equals("EQUALS", ["true"], "true", true)
    equals("NOT_EQUALS", ["true"], "true", false)
    equals("NOT_EQUALS", ["true"], "false", true)
    equals("EQUALS", [true], "true", true)
    equals("EQUALS", ["true"], "false", false)
    equals("EQUALS", [true], "false", false)
    equals("EQUALS", [false], "false", true)
    equals("EQUALS", [false], "true", false)
    equals("EQUALS", ["false"], "true", false)
  end

  it "should match string strategies correctly" do
    @field_type = "STRING"

    equals("EQUALS", %w[a b], nil, false)
    equals("EQUALS", %w[a b], "a", true)
    equals("INCLUDES", %w[a b], "a", true)
    equals("NOT_EQUALS", %w[a b], "a", false)
    equals("EXCLUDES", %w[a b], "a", false)
    equals("EXCLUDES", %w[a b], "c", true)
    equals("GREATER", %w[a b], "a", false)
    equals("GREATER_EQUALS", %w[a b], "a", true)
    equals("GREATER", %w[a b], "c", true)
    equals("LESS", %w[a b], "a", true) # < b
    equals("LESS", %w[a b], "1", true)
    equals("LESS", %w[a b], "b", false)
    equals("LESS", %w[a b], "c", false)
    equals("LESS_EQUALS", %w[a b], "a", true)
    equals("LESS_EQUALS", %w[a b], "b", true)
    equals("LESS_EQUALS", %w[a b], "1", true)
    equals("LESS_EQUALS", %w[a b], "c", false)
    equals("STARTS_WITH", ["fr"], "fred", true)
    equals("STARTS_WITH", ["fr"], "mar", false)
    equals("ENDS_WITH", ["ed"], "fred", true)
    equals("ENDS_WITH", ["fred"], "mar", false)
    equals("REGEX", ["(.*)gold(.*)"], "actapus (gold)", true)
    equals("REGEX", ["(.*)gold(.*)"], "(.*)purple(.*)", false)
  end

  it "matches semantic versions correctly" do
    @field_type = "SEMANTIC_VERSION"

    equals("EQUALS", ["2.0.3"], "2.0.3", true)
    equals("EQUALS", ["2.0.3", "2.0.1"], "2.0.3", true)
    equals("EQUALS", ["2.0.3"], "2.0.1", false)
    equals("NOT_EQUALS", ["2.0.3"], "2.0.1", true)
    equals("NOT_EQUALS", ["2.0.3"], "2.0.3", false)
    equals("GREATER", ["2.0.0"], "2.1.0", true)
    equals("GREATER", ["2.0.0"], "2.0.1", true)
    equals("GREATER", ["2.0.0"], "2.0.1", true)
    equals("GREATER", ["2.0.0"], "1.2.1", false)
    equals("GREATER_EQUALS", ["7.1.0"], "7.1.6", true)
    equals("GREATER_EQUALS", ["7.1.6"], "7.1.6", true)
    equals("GREATER_EQUALS", ["7.1.6"], "7.1.2", false)
    equals("LESS", ["2.0.0"], "1.1.0", true)
    equals("LESS", ["2.0.0"], "1.0.1", true)
    equals("LESS", ["2.0.0"], "1.9.9", true)
    equals("LESS", ["2.0.0"], "3.2.1", false)
    equals("LESS_EQUALS", ["7.1.0"], "7.0.6", true)
    equals("LESS_EQUALS", ["7.1.6"], "7.1.2", true)
    equals("LESS_EQUALS", ["7.1.2"], "7.1.6", false)
  end

  it "tests ip addresses correctly" do
    @field_type = "IP_ADDRESS"
    equals("EQUALS", ["192.168.86.75"], "192.168.86.75", true)
    equals("EQUALS", ["192.168.86.75", "10.7.4.8"], "192.168.86.75", true)
    equals("EQUALS", ["192.168.86.75", "10.7.4.8"], "192.168.83.75", false)
    equals("EXCLUDES", ["192.168.86.75", "10.7.4.8"], "192.168.83.75", true)
    equals("EXCLUDES", ["192.168.86.75", "10.7.4.8"], "192.168.86.75", false)
    equals("INCLUDES", ["192.168.86.75", "10.7.4.8"], "192.168.86.75", true)
    equals("EQUALS", ["192.168.86.75"], "192.168.86.72", false)
    equals("NOT_EQUALS", ["192.168.86.75"], "192.168.86.75", false)
    equals("NOT_EQUALS", ["192.168.86.75"], "192.168.86.72", true)
    equals("EQUALS", ["192.168.0.0/16"], "192.168.86.72", true)
    equals("EQUALS", ["192.168.0.0/16"], "192.162.86.72", false)
    equals("EQUALS", ["10.0.0.0/24", "192.168.0.0/16"], "192.168.86.72", true)
    equals("EQUALS", ["10.0.0.0/24", "192.168.0.0/16"], "172.168.86.72", false)
  end

  it "tests dates correctly" do
    @field_type = "DATE"

    equals("EQUALS", %w[2019-01-01 2019-02-01], "2019-02-01", true)
    equals("EQUALS", %w[2019-01-01 2019-02-01], "2019-02-01", true)
    equals("INCLUDES", %w[2019-01-01 2019-02-01], "2019-02-01", true)
    equals("NOT_EQUALS", %w[2019-01-01 2019-02-01], "2019-02-01", false)
    equals("EXCLUDES", %w[2019-01-01 2019-02-01], "2019-02-01", false)

    equals("EQUALS", %w[2019-01-01 2019-02-01], "2019-02-07", false)
    equals("INCLUDES", %w[2019-01-01 2019-02-01], "2019-02-07", false)
    equals("NOT_EQUALS", %w[2019-01-01 2019-02-01], "2019-02-07", true)
    equals("EXCLUDES", %w[2019-01-01 2019-02-01], "2019-02-07", true)

    equals("GREATER", %w[2019-01-01 2019-02-01], "2019-02-07", true)
    equals("GREATER_EQUALS", %w[2019-01-01 2019-02-01], "2019-02-07", true)
    equals("GREATER_EQUALS", %w[2019-01-01 2019-02-01], "2019-02-01", true)
    equals("LESS", %w[2019-01-01 2019-02-01], "2017-02-01", true)
    equals("LESS", %w[2019-01-01 2019-02-01], "2019-02-01", false)
    equals("LESS_EQUALS", %w[2019-01-01 2019-02-01], "2019-02-01", true)
    equals("LESS_EQUALS", %w[2019-01-01 2019-02-01], "2019-03-01", false)
    equals("REGEX", ["2019-.*"], "2019-03-01", true)
    equals("REGEX", ["2019-.*"], "2017-03-01", false)
    equals("REGEX", ["2019-.*", "(.*)-03-(.*)"], "2017-03-01", true)

    equals("STARTS_WITH", %w[2019 2017], "2019-02-07", true)
    equals("STARTS_WITH", ["2019"], "2017-02-07", false)

    equals("ENDS_WITH", ["01"], "2017-02-01", true)
    equals("ENDS_WITH", %w[03 02 2017], "2017-02-01", false)
  end

  it "tests numbers correctly" do
    @field_type = "NUMBER"
    equals("EQUALS", [10, 5], "5", true)
    equals("EQUALS", [5], "5", true)
    equals("EQUALS", [4], "5", false)
    equals("EQUALS", [4, 7], "5", false)
    equals("INCLUDES", [4, 7], "5", false)
    equals("NOT_EQUALS", [23, 100_923], "5", true)
    equals("EXCLUDES", [23, 100_923], "5", false) # not a comparison of numbers, so it never matches
    equals("NOT_EQUALS", [5], "5", false)
    equals("GREATER", [2, 4], "5", true)
    equals("GREATER_EQUALS", [2, 5], "5", true)
    equals("GREATER_EQUALS", [4, 5], "5", true)
    equals("LESS_EQUALS", [2, 5], "5", true)
    equals("LESS", [8, 7], "5", true)
    equals("GREATER", [7, 10], "5", false)
    equals("GREATER_EQUALS", [6, 7], "5", false)
    equals("LESS_EQUALS", [2, 3], "5", false)
    equals("LESS", [1, -1], "5", false)
  end

  it "tests datetimes correctly" do
    @field_type = "DATETIME"
    # // test equals
    equals("EQUALS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2019-02-01T01:01:01Z", true)
    equals("INCLUDES", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2019-02-01T01:01:01Z", true)
    equals("NOT_EQUALS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2019-02-01T01:01:01Z", false)
    equals("EXCLUDES", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2019-02-01T01:01:01Z", false)

    # // test not equals
    equals("EQUALS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2017-02-01T01:01:01Z", false)
    equals("INCLUDES", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2017-02-01T01:01:01Z", false)
    equals("NOT_EQUALS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2017-02-01T01:01:01Z", true)
    equals("EXCLUDES", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2017-02-01T01:01:01Z", true)

    # // test  less & less =
    equals("LESS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2016-02-01T01:01:01Z", true)
    equals("LESS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2020-02-01T01:01:01Z", false)

    equals("LESS_EQUALS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2019-02-01T01:01:01Z", true)
    equals("LESS_EQUALS", ["2019-01-01T01:01:01Z", "2019-02-01T01:01:01Z"],
           "2020-02-01T01:01:01Z", false)

    equals("REGEX", ["2019-.*"], "2019-07-06T01:01:01Z", true)
    equals("REGEX", ["2019-.*"], "2016-07-06T01:01:01Z", false)
    equals("REGEX", ["2019-.*", "(.*)-03-(.*)"], "2019-07-06T01:01:01Z", true)
    equals("REGEX", ["2019-.*", "(.*)-03-(.*)"], "2014-03-06T01:01:01Z", true)

    equals("STARTS_WITH", %w[2019 2017], "2017-03-06T01:01:01Z", true)
    equals("STARTS_WITH", ["2019"], "2017-03-06T01:01:01Z", false)
    equals("ENDS_WITH", [":01Z"], "2017-03-06T01:01:01Z", true)
    equals("ENDS_WITH", ["03", "2017", "01:01"], "2017-03-06T01:01:01Z", false)
    equals("ENDS_WITH", ["rubbish"], "2017-03-06T01:01:01Z", false)
  end

  it "does not match, or raise for, a value that makes no sense for the type" do
    { "SEMANTIC_VERSION" => ["1.2.3"], "IP_ADDRESS" => ["10.0.0.0/8"], "NUMBER" => [5], "BOOLEAN" => [true],
      "DATE" => ["2026-01-01"], "DATETIME" => ["2026-01-01T00:00:00Z"] }.each do |type, values|
      @field_type = type
      [nil, "", "kwong pastry", "\xff", :chago, "::1", "300.1.1.1"].each do |supplied|
        %w[EQUALS NOT_EQUALS GREATER INCLUDES EXCLUDES REGEX].each { |cond| equals(cond, values, supplied, false) }
      end
    end
  end

  it "ignores strategy values that make no sense for the type" do
    @field_type = "SEMANTIC_VERSION"
    equals("EQUALS", ["fwend", nil, "1.2.3"], "1.2.3", true)
    @field_type = "IP_ADDRESS"
    equals("EQUALS", ["fwend", nil, "10.0.0.0/8"], "10.1.1.1", true)
    equals("NOT_EQUALS", ["fwend", "10.0.0.0/8"], "192.168.1.1", false) # it cannot be told what is excluded
    @field_type = "STRING"
    equals("REGEX", ["(", "^pa"], "pastry", true)
    equals("REGEX", ["("], "pastry", false)
  end

  it "accepts real numbers and booleans" do
    @field_type = "NUMBER"
    equals("EQUALS", [5], 5, true)
    equals("GREATER", ["2.5"], 3.0, true)
    @field_type = "BOOLEAN"
    equals("EQUALS", ["true"], true, true)
    equals("NOT_EQUALS", [true], false, true)
  end

  it "matches text from a request, which is binary" do
    @field_type = "STRING"
    equals("STARTS_WITH", ["กรณ์"], "กรณ์นภัส".b, true)
    equals("REGEX", ["นภัส$"], "กรณ์นภัส".b, true)
  end

  it "orders versions by number" do
    @field_type = "SEMANTIC_VERSION"
    equals("GREATER", ["1.9.0"], "1.10.0", true)
    equals("LESS", ["1.10.0"], "1.10.0-beta.2", true)
    equals("LESS", ["1.0.0-beta.10"], "1.0.0-beta.2", true)
    equals("INCLUDES", ["^1.2.0"], "1.3.0", true)
    equals("EXCLUDES", ["1.x || >=3.0.0"], "2.0.0", true)
  end

  describe "with the machine in another time zone" do
    around do |example|
      zone = ENV.fetch("TZ", nil)
      ENV["TZ"] = "Asia/Bangkok"
      example.run
    ensure
      ENV["TZ"] = zone
    end

    # rollout-strategies.yaml matchers.utc_vectors
    it "reads date-times as UTC" do
      @field_type = "DATETIME"
      equals("EQUALS", ["2021-05-05T10:00:00Z"], "2021-05-05T10:00:00", true)
      equals("EQUALS", ["2021-05-05T10:00:00"], "2021-05-05T10:00:00Z", true)
      equals("GREATER", ["2021-05-05T10:00:00Z"], "2021-05-05T10:00:01.5", true)
      equals("EQUALS", ["2021-05-05T10:00:00Z"], "2021-05-05 10:00:00Z", false)
      equals("EQUALS", ["2021-05-05T10:00:00Z"], Time.new(2021, 5, 5, 17, 0, 0, "+07:00"), true)
      @field_type = "DATE"
      equals("EQUALS", ["2020-06-15"], "2020-06-15T23:30:00", true)
      equals("EQUALS", ["2020-06-15"], "2020-06-16T05:00:00+07:00", true)
      equals("EQUALS", ["2020-06-15"], Date.new(2020, 6, 15), true)
      equals("EQUALS", ["2020-06-15"], 1_592_179_200_000, false)
    end
  end

  it "ignores ranges with an invalid pre-release" do
    @field_type = "SEMANTIC_VERSION"
    ["1.2.3-01", ">=1.2.3-01", "1.2.3-01 - 2.0.0", "1.2.3-0 - 1.2.3-01"].each do |range|
      equals("INCLUDES", [range], "1.2.3-1", false)
    end
    equals("INCLUDES", ["1.2.3-0a.1"], "1.2.3-0a.1", true)
  end

  # what node-semver 7.8.1 says of each
  it "ignores a version range with a number that is too large, or whose end would be" do
    @field_type = "SEMANTIC_VERSION"
    max = (2**53) - 1
    ["^#{max + 1}.0.0", "^#{max}.0.0", "#{max}.x", "1.2.3 || #{max + 1}.0.0"].each do |range|
      ["#{max + 1}.0.0", "#{max}.0.0", "1.2.3"].each do |supplied|
        equals("INCLUDES", [range], supplied, false)
        equals("EXCLUDES", [range], supplied, true)
      end
    end
    equals("INCLUDES", [">=#{max}.0.0"], "#{max}.0.0", true)
    equals("EQUALS", ["#{max + 1}.0.0"], "#{max + 1}.0.0", true)
  end
end
