require 'rails_helper'

# ai/editorial-controls-plan.md §2.6 (BE-1) — real-concurrency
# regressions for the cocktail row lock shared by publish, unpublish,
# update, destroy and LikesController#create.
#
# Each example holds the cocktail's row lock in a second thread (its own
# database connection) and makes a conflicting change inside that
# transaction. It then issues the request under test, which must block on
# the lock. The holder commits only once Postgres reports a session
# blocked by the holder's own backend (pg_blocking_pids), so the
# interleaving is deterministic rather than timing-based: the request's own pre-lock read sees the old,
# committed state, and only a check made *under* the lock sees the
# holder's change. Against the pre-BE-1 controllers every example here
# fails (the request acts on the stale read).
#
# This needs committed data visible to two connections, so transactional
# fixtures are off for this file only. Each example stops its lock holder
# (killing it after a bounded wait) and then deletes exactly the rows it
# created. An interrupted run can leave those rows behind in the test
# database.
RSpec.describe 'Cocktail row locking', type: :request do
  self.use_transactional_tests = false

  let(:editor) { create(:user, :editor) }
  let(:cocktails) { [] }
  let(:holders) { [] }

  after do
    # Stop every holder first so none still has a lock or an open
    # transaction when the rows are deleted.
    holders.each { |thread| stop_holder(thread) }
    # Deleting under a live holder could block on its lock or race its
    # commit, so leave the rows and fail loudly instead.
    raise 'a lock holder thread is still running; its rows were not cleaned up' if holders.any?(&:alive?)

    cocktail_ids = cocktails.map(&:id)
    Like.where(liked_cocktail_id: cocktail_ids).or(Like.where(liker_id: editor.id)).delete_all
    Cocktail.where(id: cocktail_ids).delete_all
    Category.where(id: cocktails.map(&:category_id)).delete_all
    User.where(id: [editor.id, *cocktails.map(&:submitted_by_id)]).delete_all
  end

  # Holds `cocktail`'s row lock in another thread, applies `change` to the
  # locked row inside that transaction, and commits once some session is
  # blocked by this holder (or after `timeout`). Returns the thread; its
  # value is true when a blocked session was observed.
  def hold_row_lock(cocktail, timeout: 5, &change)
    locked = Queue.new
    holders << Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Cocktail.transaction do
          # Bounds every lock wait in the holder, so it can't hang on a
          # lock held elsewhere and outlive the example.
          connection.execute("SET LOCAL lock_timeout = '5s'")
          change.call(Cocktail.lock.find(cocktail.id))
          locked << :locked
          blocked_session_observed?(connection, timeout)
        end
      end
    ensure
      locked << :done # never leave the example waiting on a dead thread
    end
    raise 'lock holder failed before taking the lock' unless locked.pop(timeout: 10) == :locked

    holders.last
  end

  # Waits for a holder to finish; on timeout (join returns nil) kills it,
  # which rolls its transaction back and returns its connection. join
  # re-raises a holder's exception; the example already reports it (via
  # thread.value or the 'lock holder failed' raise), so it is not
  # raised again here.
  def stop_holder(thread)
    return if thread.join(10)

    thread.kill
    thread.join(5)
  rescue StandardError
    nil
  end

  # True once a session is blocked by *this* holder's backend, so other
  # sessions or databases waiting on unrelated locks can't end the wait
  # early.
  def blocked_session_observed?(connection, timeout)
    holder_pid = connection.select_value('SELECT pg_backend_pid()')
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if connection.select_value(
        "SELECT 1 FROM pg_stat_activity WHERE #{Integer(holder_pid)} = ANY(pg_blocking_pids(pid)) LIMIT 1"
      )
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end

  def submitted_cocktail(**attrs)
    create(:cocktail, submitted_by: editor, **attrs).tap { |cocktail| cocktails << cocktail }
  end

  it 'refuses a like when the cocktail is unpublished while the like waits for the lock' do
    cocktail = submitted_cocktail(published_at: Time.current, creator_unknown: true)
    holder = hold_row_lock(cocktail) { |c| c.update!(published_at: nil) }

    post '/likes', params: { liked_cocktail_id: cocktail.id }, headers: auth_headers_for(editor)

    expect(holder.value).to be(true)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body['errors'][0]['code']).to eq('cocktail_not_published')
    expect(Like.where(liked_cocktail_id: cocktail.id)).to be_empty
  end

  it 'refuses a delete when a like is committed while the delete waits for the lock (no orphaned like)' do
    cocktail = submitted_cocktail
    holder = hold_row_lock(cocktail) { |c| Like.create!(liker: editor, liked_cocktail: c) }

    delete "/cocktails/#{cocktail.id}", headers: auth_headers_for(editor)

    expect(holder.value).to be(true)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(Cocktail.exists?(cocktail.id)).to be(true)
    expect(Like.where(liked_cocktail_id: cocktail.id).count).to eq(1)
  end

  it 'refuses a delete when the cocktail is published while the delete waits for the lock' do
    cocktail = submitted_cocktail(creator_unknown: true)
    holder = hold_row_lock(cocktail) { |c| c.update!(published_at: Time.current) }

    delete "/cocktails/#{cocktail.id}", headers: auth_headers_for(editor)

    expect(holder.value).to be(true)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(Cocktail.exists?(cocktail.id)).to be(true)
  end

  it 'validates publish against data changed while the publish waits for the lock' do
    cocktail = submitted_cocktail(creator_unknown: true)
    holder = hold_row_lock(cocktail) { |c| c.update!(execution: '') }

    post "/cocktails/#{cocktail.id}/publish", headers: auth_headers_for(editor)

    expect(holder.value).to be(true)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(cocktail.reload.published_at).to be_nil
  end

  it 'validates an update against a publish committed while the update waits for the lock' do
    cocktail = submitted_cocktail(creator_unknown: true)
    holder = hold_row_lock(cocktail) { |c| c.update!(published_at: Time.current) }

    patch "/cocktails/#{cocktail.id}", params: { cocktail: { execution: '' } }, headers: auth_headers_for(editor)

    expect(holder.value).to be(true)
    expect(response).to have_http_status(:unprocessable_entity)
    cocktail.reload
    expect(cocktail.published_at).to be_present
    expect(cocktail.execution).to be_present
  end

  it 'returns 404 when the cocktail is deleted while a like waits for the lock' do
    cocktail = submitted_cocktail(published_at: Time.current, creator_unknown: true)
    holder = hold_row_lock(cocktail) { |c| c.update!(published_at: nil) && c.destroy! }

    post '/likes', params: { liked_cocktail_id: cocktail.id }, headers: auth_headers_for(editor)

    expect(holder.value).to be(true)
    expect(response).to have_http_status(:not_found)
    expect(Like.where(liked_cocktail_id: cocktail.id)).to be_empty
  end
end
