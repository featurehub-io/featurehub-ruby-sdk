# frozen_string_literal: true

require "json"

# The conformance suite of featurehub-sdk-docs specs/rollout-strategies.yaml. The fixture is a copy of the one there
# (specs/fixtures/typescript_golden.json), and must stay identical to it.
RSpec.describe "rollout strategies conformance" do
  fixture = JSON.parse(File.read(File.expand_path("../../../fixtures/typescript_golden.json", __dir__),
                                 encoding: "UTF-8"))

  def evaluate(strategies, attributes, feature_id)
    context = FeatureHub::Sdk::ClientContext.new(nil, attributes)
    strategies = strategies.map { |s| FeatureHub::Sdk::Impl::RolloutStrategy.new(s) }
    result = FeatureHub::Sdk::Impl::ApplyFeature.new.apply(strategies, "ling", feature_id, context)
    [result.matched, result.value]
  end

  it "gives every percentage" do
    calculator = FeatureHub::Sdk::Impl::Murmur3PercentageCalculator.new
    wrong = fixture["percentage"].reject do |c|
      calculator.determine_client_percentage(c["key"], c["id"]) == c["value"]
    end
    expect(wrong).to eq([])
  end

  fixture["matchers"].group_by { |c| c["type"] }.each do |type, cases|
    it "matches #{type} attributes" do
      wrong = cases.reject do |c|
        strategy = { "id" => "orm", "value" => "x",
                     "attributes" => [{ "conditional" => c["conditional"], "fieldName" => "f", "type" => type,
                                        "values" => c["values"] }] }
        # "throw" is where TypeScript raised, which must be no match
        evaluate([strategy], { "f" => [c["supplied"]] }, "isaan").first == (c["result"] == true)
      end
      expect(wrong).to eq([])
    end
  end

  # "empty strategy first" records a TypeScript bug that must not be reproduced
  fixture["apply"].reject { |c| c["name"] == "empty strategy first" }.group_by { |c| c["name"] }.each do |name, cases|
    it "applies strategies: #{name}" do
      wrong = cases.reject do |c|
        evaluate(c["strategies"], c["context"], c["featureValueId"]) == [c["matched"], c["value"]]
      end
      expect(wrong).to eq([])
    end
  end

  def matches?(type, conditional, value, supplied)
    strategy = { "id" => "orm", "value" => "x",
                 "attributes" => [{ "conditional" => conditional, "fieldName" => "f", "type" => type,
                                    "values" => [value] }] }
    evaluate([strategy], { "f" => [supplied] }, "isaan").first
  end

  # rollout-strategies.yaml matchers.regex_vectors, and others checked with Node
  [['^[\w-\.]+$', "kwong-pastry.co", true], ['^[\w-.]+$', "kwong-pastry.co", true], ['^a\_b$', "a_b", true],
   ["^a[^]b$", "a\nb", true], ['^\s$', "\u00a0", true], ['^\S$', "\u00a0", false], ['^[\S]$', "\u2003", false],
   ["^a.b$", "a\rb", false], ["[]", "a", false], ['é\b', "é", false], ['\bé', "aé", true], ['^\h\Z$', "hZ", true],
   ["^[a&&b]+$", "a&b", true], ["^{,2}$", "{,2}", true], ["^[+--]+$", "+,-", true], ["a++", "aa", false],
   ["^*", "a", false], ["(?i)LING", "ling", false], ["(?<=orm)korn", "ormkorn", true],
   ['^\p{L}$', "p{L}", true], ['^\p{L}$', "o", false], ['^\pL$', "pL", true], ['^\p{2}$', "pp", true],
   ['^[\p{L}]$', "L", true], ['^[\p{L}]$', "o", false], ['^\P{L}$', "P{L}", true], ['^\P{L}$', "1", false],
   ['^\k$', "k", true], ['^\k<a>$', "k<a>", true], ['^[\k]$', "k", true], ['^(?<!a)\k<a>$', "k<a>", true],
   ['^[(?<a>]\k<a>$', "<k<a>", true], ['^\(?<a>\k<a>$', "(<a>k<a>", true], ['^(?<a>or|m)\k<a>$', "oror", true],
   ['^(?<a>or|m)\k<a>$', "orm", false], ['(?<a>m)\k', "mk", false],
   ['^\x$', "x", true], ['^\u$', "u", true], ['^\u12$', "u12", true], ['^\x4$', "x4", true],
   ['^\u{2}$', "uu", true], ['^[\u{2}]$', "2", true], ['^[\x]$', "x", true], ['^\\\\u{2}$', '\\uu', true],
   ['^\u0041$', "A", true], ['^\x41$', "A", true], ['^\c$', '\\c', true], ['^[\c]$', "\\", true],
   ['(?<a>m)[\k]', "mk", false], ['(?<a>m)\k<b>', "mm", false], ["(?<a>m)\\k'a'", "mm", false],
   ['(?<$>a)\k<$>', "aa", true], ["(?<$>a)$", "ab", false], ['(?<a$b>x)\k<a$b>$', "xx", true],
   ['(?<\u0061>a)\k<\u0061>', "aa", true], ['(?<\u{61}>a)\k<a>', "aa", true], ['(?<a>a)\k<\u{0061}>$', "ab", false],
   ['(?<a\u0024>a)\k<a$>', "aa", true], ['(?<\ud835\udc9c>a)\k<\u{1d49c}>', "aa", true],
   # what a name can have is what a JavaScript identifier can
   ["(?<℘>x)\\k<℘>", "xx", true], ["(?<ⅷ·>x)\\k<ⅷ·>", "xx", true], ["(?<a\u200d>x)", "x", true],
   ["(?<a‿b>x)\\k<a‿b>", "xx", true], ["(?<‿b>x)", "x", false], ["(?<①>x)", "x", false], ["(?<ः>x)", "x", false],
   ['(?<\u2118>x)\k<℘>', "xx", true], ['(?<\u0031>a)', "a", false], ['(?<\u{110000}>a)', "a", false],
   ['(?<\ud835>a)', "a", false],
   ['(?<a\u002d>a)', "a", false], ['(?<a>a)\k<\u0062>', "aa", false], ['^\k<\u0061>$', "k<a>", true],
   ['^[\c_]$', "\x1f", true], ['^[\c_]$', "_", false], ['^[\c0]$', "\x10", true], ['^[\c9-\c_]$', "\x1a", true],
   ['^[\c!]$', "\\", true], ['\c0', '\c0', true], ['^[\cA]$', "\x01", true]]
    .each do |pattern, text, result|
    it "finds #{pattern} in #{text.inspect}: #{result}" do
      expect(matches?("STRING", "REGEX", pattern, text)).to be(result)
    end
  end

  # matchers.unicode_vectors: a composed letter is not the same as one that is decomposed
  [["EQUALS", "\u00e9", "e\u0301", false], ["NOT_EQUALS", "\u00e9", "e\u0301", true],
   ["ENDS_WITH", "\u00e9", "cafe\u0301", false], ["STARTS_WITH", "e", "e\u0301", true],
   ["INCLUDES", "\u0301", "e\u0301", true]].each do |conditional, value, supplied, result|
    it "evaluates #{supplied.dump} #{conditional} #{value.dump} as #{result}" do
      expect(matches?("STRING", conditional, value, supplied)).to be(result)
    end
  end

  # matchers.mixed_regex_vectors
  [["a++", "orm", true], ["(", "orm", true], ["[z-a]", "ling", false]].each do |invalid, supplied, result|
    it "finds ^orm$ or the invalid #{invalid} in #{supplied}: #{result}, in either order" do
      [[invalid, "^orm$"], ["^orm$", invalid]].each do |values|
        strategy = { "id" => "orm", "value" => "x",
                     "attributes" => [{ "conditional" => "REGEX", "fieldName" => "f", "type" => "STRING",
                                        "values" => values }] }
        expect(evaluate([strategy], { "f" => [supplied] }, "isaan").first).to be(result)
      end
    end
  end

  # matchers.mixed_ip_vectors
  [["EQUALS", "2001:db8::/32", "10.1.1.1", true], ["INCLUDES", "10.0.0.0/33", "10.1.1.1", true],
   ["EQUALS", "2001:db8::/32", "8.8.8.8", false], ["NOT_EQUALS", "2001:db8::/32", "8.8.8.8", false],
   ["EXCLUDES", "10.0.0.0/33", "8.8.8.8", false]].each do |conditional, invalid, supplied, result|
    it "evaluates #{supplied} #{conditional} 10.0.0.0/8 and the invalid #{invalid} as #{result}, in either order" do
      [[invalid, "10.0.0.0/8"], ["10.0.0.0/8", invalid]].each do |values|
        strategy = { "id" => "orm", "value" => "x",
                     "attributes" => [{ "conditional" => conditional, "fieldName" => "ip", "type" => "IP_ADDRESS",
                                        "values" => values }] }
        expect(evaluate([strategy], { "ip" => [supplied] }, "isaan").first).to be(result)
      end
    end
  end

  # matchers.invalid_date_vectors
  it "takes only real dates and times" do
    aggregate_failures do
      %w[2020-13-45 2020-00-10 2020-02-30 2021-02-29 2020-04-31 2020-02-30T10:00:00Z 2021-05-05T24:00:00Z
         2021-05-05T10:60:00Z 2021-05-05T23:59:60Z 2021-05-05T10:00:00+24:00 2021-05-05T10:00:00+05:75
         2021-05-05T10:00:00+99:99].each do |text|
        %w[DATE DATETIME].each { |type| expect(matches?(type, "NOT_EQUALS", "1999-01-01", text)).to be(false), text }
      end
      %w[2020-02-29 2021-05-05T23:59:59Z 2021-05-05T10:00:00+23:59].each do |text|
        %w[DATE DATETIME].each { |type| expect(matches?(type, "NOT_EQUALS", "1999-01-01", text)).to be(true), text }
      end
    end
  end

  it "reads old dates by the Gregorian calendar, as JavaScript does" do
    expect(matches?("DATE", "EQUALS", "1582-10-10", "1582-10-10")).to be(true)
    expect(matches?("DATETIME", "EQUALS", "1582-10-10T00:00:00Z", "1582-10-10")).to be(true)
    expect(matches?("DATE", "NOT_EQUALS", "1999-01-01", "1500-02-29")).to be(false)
  end

  # percentage_key_for: a list is never "no value", but a value that JavaScript takes as false is
  it "makes the percentage key from lists and single values" do
    strategy = Struct.new(:percentage_attributes) { def percentage_attributes? = true }.new(["country"])
    { [] => "", [false] => "false", [0] => "0", [""] => "", [nil] => "", %w[isaan chago] => "isaan,chago",
      0 => "<none>", false => "<none>", "" => "<none>", nil => "<none>", Float::NAN => "<none>",
      "isaan" => "isaan" }.each do |value, key|
      context = FeatureHub::Sdk::ClientContext.new(nil).country(value)
      expect(FeatureHub::Sdk::Impl::ApplyFeature.determine_percentage_key(context, strategy)).to eq(key), value.inspect
      context = FeatureHub::Sdk::ClientContext.new(nil).country(["fiona"]).country(value)
      expect(FeatureHub::Sdk::Impl::ApplyFeature.determine_percentage_key(context, strategy)).to eq(key), value.inspect
    end
  end

  # from node-semver 7.8.1
  it "reads a range as node-semver does" do
    { "==1.2.3" => false, "=1.2.3" => true, ">==1.2.3" => false, "=v1.2.3" => true, "vv1.2.3" => false,
      "v=1.2.3" => false, "^=1.2.3" => true, "~=1.2.3" => true, "^ v1.2.3" => true, "==1.2.3 - 2" => false,
      "v1.2.3 - 2" => true, "=1.2.3 - 2" => false }.each do |range, valid|
      expect(matches?("SEMANTIC_VERSION", "INCLUDES", range, "1.2.3")).to be(valid), range
      # one that is not a range is ignored
      expect(matches?("SEMANTIC_VERSION", "EXCLUDES", range, "1.2.3")).to be(!valid), range
    end
    { "^1.2.x-beta" => false, "~1.2.x-beta" => false, "1.2.x-beta - 2" => false, "^1.2.0-beta" => true,
      "~1.2.0-beta" => true, "1.2.0-beta - 2" => true }.each do |range, included|
      expect(matches?("SEMANTIC_VERSION", "INCLUDES", range, "1.2.0-beta")).to be(included), range
    end
  end

  # from node-semver 7.8.1: build metadata is removed from anywhere in a range
  it "ignores build metadata in a range, though a part is missing" do
    ["^1.2+build", "~1.2+b.1", "1+b", ">=1.2+b <1.4+c", "1.2+b - 1.4+c", "1.x+b", "^1.2 +b", "2.x || 1.2+b", "^1.2+01"]
      .each do |range|
      expect(["1.2.5", "2.5.0"].map { |version| matches?("SEMANTIC_VERSION", "INCLUDES", range, version) })
        .to eq([true, range.start_with?("2")]), range
    end
    ["^1.2+", "^1.2+b_c", "1.2 + b"].each do |range|
      expect(matches?("SEMANTIC_VERSION", "INCLUDES", range, "1.2.5")).to be(false), range
    end
  end

  # and one alternative that is any version is the whole range, which has no pre-releases
  it "includes no pre-release if an alternative is any version" do
    ["* || >=1.2.3-beta", ">=1.2.3-beta || *", ">=0.0.0 || 1.2.3-beta", "|| 1.2.3-beta", ">=0 || 1.2.3-beta",
     "^x || 1.2.3-beta", "* * || 1.2.3-beta", "* - * || 1.2.3-beta"].each do |range|
      expect(%w[1.2.3-beta 3.0.0].map { |version| matches?("SEMANTIC_VERSION", "INCLUDES", range, version) })
        .to eq([false, true]), range
    end
    expect(matches?("SEMANTIC_VERSION", "INCLUDES", "0.0.0-0 ~0", "0.0.0-0")).to be(true)
    [">=0.0.0-0 || 1.2.3-beta", "* >=1.2.3-beta || 1", "<* || 1.2.3-beta"].each do |range|
      expect(matches?("SEMANTIC_VERSION", "INCLUDES", range, "1.2.3-beta")).to be(true), range
    end
  end

  it "does not match an attribute of a type it does not know" do
    ["COLOUR", nil].product(%w[EQUALS NOT_EQUALS EXCLUDES REGEX]).each do |type, conditional|
      expect(matches?(type, conditional, "tofu", "char-siu")).to be(false)
    end
  end

  it "takes a session without values to be the percentage key, and so none, rather than the user" do
    strategies = [{ "id" => "b", "percentage" => 1_000_000, "value" => "all" }]
    expect(evaluate(strategies, { session: [], userkey: "orm" }, "fv").first).to be(false)
  end

  it "is not affected by a strategy with neither a percentage nor attributes" do
    strategies = [{ "id" => "a", "value" => "never" }, { "id" => "b", "percentage" => 1_000_000, "value" => "all" }]
    expect(evaluate(strategies, { userkey: "orm" }, "fv")).to eq([true, "all"])
  end
end
