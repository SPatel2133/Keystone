require "minitest/autorun"
require_relative "../../lib/event_consumer/bundle"
require_relative "../support/demo_recorder"

# The page only replays recordings, so they must match what the code does today.
class ShopifyDemoPageTest < Minitest::Test
  DEMO = File.expand_path("../../docs/demo", __dir__)

  def setup
    @page = File.read(File.join(DEMO, "index.html"), encoding: "UTF-8")
    @data = JSON.parse(File.read(File.join(DEMO, "data.json")))
  end

  # Log sizes can shift with the SQLite version; what each step held cannot.
  def test_a_fresh_run_matches_the_recording
    fresh = JSON.parse(JSON.generate(DemoRecorder.record))
    assert_equal fresh.fetch("crashes"), @data.fetch("crashes"), "run bin/record-demo"
    assert_equal fresh.fetch("missed"), @data.fetch("missed"), "run bin/record-demo"
    held = ->(data) { data.fetch("power").fetch("states").map { |state| state.except("flushed") } }
    assert_equal held.call(fresh), held.call(@data), "run bin/record-demo"
  end

  def test_the_recorded_cuts_never_lose_a_confirmed_webhook
    states, cuts = @data.fetch("power").values_at("states", "cuts")
    assert_operator cuts.size, :>, 100
    assert_equal cuts.sort_by { |offset, garbage, _| [offset, garbage] }, cuts
    cuts.each do |offset, _garbage, index|
      assert_equal states.rindex { |state| state.fetch("flushed") <= offset }, index
    end
  end

  def test_every_recorded_step_has_its_words_on_the_page
    @data.fetch("crashes").each do |run|
      words = @page[/#{run.fetch("id")}: \{.*?story: \{(.*?)\}/m, 1]
      run.fetch("steps").each { |step| assert_includes words, "#{step.fetch("label")}: [" }
    end
    words = @page[/const MISSED = \{(.*?)\};/m, 1]
    @data.fetch("missed").fetch("steps").each { |step| assert_includes words, "#{step.fetch("label")}: [" }
  end

  def test_the_page_says_what_is_simulated_and_loads_nothing_from_elsewhere
    assert_includes @page, "Shopify itself is simulated."
    assert_includes @page, "not by pulling a plug"
    assert_empty @page.scan(/(?:src|href)="(?!https:\/\/github\.com\/SPatel2133\/Keystone)[^"]*"/)
    assert_equal ["data.json"], @page.scan(/fetch\("([^"]+)"\)/).flatten
    assert_includes File.read(File.join(DEMO, "../index.html"), encoding: "UTF-8"), 'content="0; url=demo/"'
  end
end
