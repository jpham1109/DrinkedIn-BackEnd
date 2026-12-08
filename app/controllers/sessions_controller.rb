# frozen_string_literal: true

class SessionsController < ApplicationController
  before_action :require_login, only: :show

  # AccountSerializer (not the public UserSerializer) — this is always
  # and only the authenticated account's own view of itself.
  #
  # with_follow_identities: a separate preloaded reload, not a change to
  # current_user's own memoized resolution (AuthenticatesRequest) — that
  # method is shared by every controller's auth checks, not just this
  # serialization, so it stays untouched. Avoids N+1 on
  # AccountSerializer's enriched followed_users/following_users
  # (confirmed via a query-count spec).
  def show
    # Scoped to the viewer, an editor's own account includes draft ids
    # and draft likes — the same no-store rule as any response that can
    # carry editor-only data (CocktailsController#set_draft_cache_headers).
    response.headers['Cache-Control'] = 'private, no-store' if current_user.editor?
    render_success(User.with_follow_identities.find(current_user.id), serializer: AccountSerializer,
                                                                      scope: current_user)
  end

  # PR 1's skip_forgery_protection only: :create is removed here (PR 2) —
  # login now establishes a session, so it must be CSRF-protected like any
  # other cookie-authenticated mutation. This ships in the same deploy as
  # the frontend's CSRF/credentials transport (ai/auth-migration-plan.md
  # PR 2, "Sequencing correction") — there is no safe intermediate state
  # between the two.
  #
  # The jwt field (PR 2's temporary compatibility with the pre-cutover
  # bearer-JWT frontend) is removed here (PR 5) — the frontend has used
  # session/CSRF auth exclusively since PR 3/4, so there's no remaining
  # consumer of it.
  def create
    user = User.find_by(username: session_params[:username])
    if user&.authenticate(session_params[:password])
      reset_session
      session[:user_id] = user.id
      # Same preloaded-reload reasoning as #show above.
      render_success({ user: AccountSerializer.new(User.with_follow_identities.find(user.id)) }, status: :ok)
    else
      # Unknown username and wrong password return the same error —
      # deliberately not distinguished, to avoid formalizing username
      # enumeration into the API contract (ai/auth-migration-plan.md PR 2).
      render_error(
        code: 'authentication_required',
        message: 'Invalid username or password',
        status: :unauthorized
      )
    end
  end

  # Idempotent with respect to login state — safe to call whether or not
  # a session currently exists, since reset_session just clears/rotates
  # either way. Deliberately NOT exempt from CSRF: unlike create/signup,
  # nothing calls this endpoint yet, so there's no existing-frontend
  # compatibility constraint that would justify skipping the check.
  def destroy
    reset_session
    head :no_content
  end

  private

  def session_params
    params.require(:session).permit(:username, :password)
  end

  # current_user is always blank on a login attempt by definition — the
  # default authentication_required-takes-priority rule (ApplicationController)
  # would mask every CSRF failure here as "you must be logged in," which
  # makes no sense for the request that IS the attempt to log in. Always
  # surface the real problem instead.
  def prefer_authentication_error_over_csrf?
    return false if action_name == 'create'

    super
  end
end
