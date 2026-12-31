require_relative 'test_helper'

class GraphQL::Batch::LoaderTest < Minitest::Test
  class GroupCountLoader < GraphQL::Batch::Loader
    def initialize(key)
    end

    def perform(keys)
      keys.each { |key| fulfill(key, keys.size) }
    end
  end

  class EchoLoader < GraphQL::Batch::Loader
    def perform(keys)
      keys.each { |key| fulfill(key, key) }
    end
  end

  class IncrementLoader < GraphQL::Batch::Loader
    def perform(keys)
      keys.each { |key| fulfill(key, key + 1) }
    end
  end

  class BrokenLoader < GraphQL::Batch::Loader
    def perform(keys)
    end
  end

  class NestedLoader < GraphQL::Batch::Loader
    def perform(keys)
      keys.each { |key| fulfill(key, EchoLoader.load(key)) }
    end
  end

  class DerivedCacheKeyLoader < EchoLoader
    def cache_key(load_key)
      load_key.to_s
    end
  end

  class FulfillingStatusLoader < GraphQL::Batch::Loader
    def perform(keys)
      keys.each do |key|
        fulfill(key, key)
        fulfill(key, fulfilled?(key))
      end
    end
  end

  class FulfillingStatusNestedLoader < GraphQL::Batch::Loader
    def perform(keys)
      keys.each do |key|
        fulfill(key, EchoLoader.load(key))
        fulfill(key, fulfilled?(key))
      end
    end
  end

  class ExplodingLoader < GraphQL::Batch::Loader
    def perform(_keys)
      raise 'perform failed'
    end
  end

  class FailAfterFulfillLoader < GraphQL::Batch::Loader
    def perform(keys)
      keys.each { |key| fulfill(key, key) }
      raise "after fulfillment"
    end
  end

  class FailAfterPartialFulfillLoader < GraphQL::Batch::Loader
    def perform(keys)
      fulfill(keys.first, keys.first)
      raise "after partial fulfillment"
    end
  end

  class KwargsGroupCountLoader < GraphQL::Batch::Loader
    def initialize(group, key: :id, preload: true, **conditions)
    end

    def perform(keys)
      keys.each { |key| fulfill(key, keys.size) }
    end

    # Re-passes kwargs through a method that destructures them. On Ruby 4.0,
    # `...` forwarding shares the kwargs hash across expansion sites, so
    # destructuring in `new(...)` would drain the hash stored in the loader key.
    def self.load_via_intermediary(group, load_key, key: :id, preload: true, **conditions)
      self.for(group, key: key, preload: preload, **conditions).load(load_key)
    end
  end

  def setup
    GraphQL::Batch::Executor.current = GraphQL::Batch::Executor.new
  end

  def teardown
    GraphQL::Batch::Executor.current = nil
  end

  def test_no_executor
    GraphQL::Batch::Executor.current = nil

    assert_raises(GraphQL::Batch::NoExecutorError) do
      EchoLoader.for
    end
  end

  def test_single_query
    assert_equal 1, GroupCountLoader.for('single').load('first').sync
  end

  def test_query_group
    group = Promise.all([
      GroupCountLoader.for('two').load(:a),
      GroupCountLoader.for('one').load(:a),
      GroupCountLoader.for('two').load(:b),
    ])
    assert_equal [2, 1, 2], group.sync
  end

  def test_query_group_with_kwargs_forwarded_via_intermediary
    group = Promise.all([
      KwargsGroupCountLoader.load_via_intermediary('two', :a),
      KwargsGroupCountLoader.load_via_intermediary('one', :a),
      KwargsGroupCountLoader.load_via_intermediary('two', :b),
    ])
    assert_equal [2, 1, 2], group.sync
  end

  def test_query_many
    assert_equal [:a, :b, :c], EchoLoader.load_many([:a, :b, :c]).sync
  end

  def test_empty_group_query
    assert_equal [], Promise.all([]).sync
  end

  def test_group_query_with_non_queries
    assert_equal [1, :a, 'b'], Promise.all([1, :a, 'b']).sync
  end

  def test_group_query_with_some_queries
    group = Promise.all([
      GroupCountLoader.for("two").load(:a),
      'one',
      GroupCountLoader.for("two").load(:b),
    ])
    assert_equal [2, 'one', 2], group.sync
  end

  def test_then
    assert_equal 3, GroupCountLoader.for("single").load(:a).then { |value| value + 2 }.sync
  end

  def test_then_error
    query = GroupCountLoader.for("single").load(:a).then { raise "oops" }
    err = assert_raises(RuntimeError) do
      query.sync
    end
    assert_equal 'oops', err.message
  end

  def test_on_reject_without_error
    assert_equal 3, GroupCountLoader.for("single").load(:a).then { |value| value + 2 }.then(nil, ->(err) { err.message }).sync
  end

  def test_rescue_with_error
    query = GroupCountLoader.for("single").load(:a).then { raise "oops" }.then(nil, ->(err) { err.message })
    assert_equal 'oops', query.sync
  end

  def test_query_in_callback
    assert_equal 5, EchoLoader.load(4).then { |value| EchoLoader.load(value + 1) }.sync
  end

  def test_broken_promise_loader_check
    promise = BrokenLoader.load(1)
    promise.wait
    assert_equal GraphQL::Batch::BrokenPromiseError, promise.reason.class
    assert_equal "#{BrokenLoader.name} didn't fulfill promise for key 1", promise.reason.message
  end

  def test_nested_promise_loader_check
    promise = NestedLoader.load(1)
    promise.wait
    assert_equal false, promise.pending?
    assert_equal false, promise.rejected?
    assert_equal true, promise.fulfilled?
    assert_equal 1, promise.value
  end

  def test_loader_class_grouping
    group = Promise.all([
      EchoLoader.load(:a),
      IncrementLoader.load(1),
    ])
    assert_equal [:a, 2], group.sync
  end

  def test_load_after_perform
    loader = EchoLoader.for
    promise1 = loader.load(:a)
    assert_equal :a, promise1.sync
    assert_equal :b, loader.load(:b).sync
    assert_equal promise1, loader.load(:a)
  end

  def test_load_on_different_loaders
    loader = EchoLoader.for
    assert_equal :a, loader.load(:a).sync
    loader2 = EchoLoader.for

    promise = loader2.load(:b)
    promise2 = loader.load(:c)

    assert_equal :b, promise.sync
    assert_equal :c, promise2.sync
  end

  def test_fulfilling_status
    assert FulfillingStatusLoader.load(1).sync
  end

  def test_nested_loader_fulfilling_status
    assert FulfillingStatusNestedLoader.load(1).sync
  end

  def test_derived_cache_key
    assert_equal [:a, :b, :a], DerivedCacheKeyLoader.load_many([:a, :b, "a"]).sync
  end

  def test_loader_for_without_load
    loader = EchoLoader.for
    GraphQL::Batch::Executor.current.wait_all
  end

  def test_loader_without_executor
    loader1 = GroupCountLoader.new('one')
    loader2 = GroupCountLoader.new('two')
    group = Promise.all([
      loader2.load(:a),
      loader1.load(:a),
      loader2.load(:b),
    ])
    assert_equal [2, 1, 2], group.sync
  end

  def test_loader_with_failing_perform
    error_message = nil
    promise = ExplodingLoader.load([1]).then(nil, ->(err) { error_message = err.message } ).sync
    assert_equal 'perform failed', error_message
  end

  def test_loader_raises_after_fulfilling_all_promises
    error = assert_raises(RuntimeError) { FailAfterFulfillLoader.load(:a).sync }
    assert_equal "after fulfillment", error.message
  end

  def test_loader_rejects_pending_promises_after_partial_fulfillment
    loader = FailAfterPartialFulfillLoader.for
    fulfilled = loader.load(:a)
    pending = loader.load(:b)

    error = assert_raises(RuntimeError) { pending.sync }
    assert_equal "after partial fulfillment", error.message
    assert_equal :a, fulfilled.sync
  end

  def test_prime
    loader = EchoLoader.for
    loader.prime(:a, :prepared_value)

    assert_equal :prepared_value, loader.load(:a).sync
    assert_equal [:prepared_value, :b, :c], loader.load_many([:a, :b, :c]).sync
  end

  def test_will_not_call_perform_if_fully_primed
    loader = ExplodingLoader.for
    loader.prime(:a, 1)
    loader.prime(:b, 2)

    assert_equal [1, 2], loader.load_many([:a, :b]).sync
  end

  def test_priming_a_key_already_in_queue_does_nothing
    loader = EchoLoader.for

    promise = loader.load(:a)

    loader.prime(:a, :not_a)

    assert_equal :a, promise.sync
  end

  def test_prime_will_not_replace_already_cached_value
    loader = EchoLoader.for

    assert_equal :a, loader.load(:a).sync

    loader.prime(:a, :not_a)

    assert_equal :a, loader.load(:a).sync
  end
end
