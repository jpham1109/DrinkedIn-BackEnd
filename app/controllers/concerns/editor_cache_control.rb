# frozen_string_literal: true

# Publication-lifecycle workstream (2026-11-18), extended after the BE-1
# independent review (finding 3, 2026-12-10): a response that can carry
# unpublished (draft) data must never be stored by any cache. Drafts
# reach a response only when the viewer is an editor, so the rule keys
# on the viewer, not on the records rendered.
#
# Declare it in a controller with
#   no_store_for_editors only: %i[index show]
# Declared before the controller's other before_actions, so an editor
# also gets the header on a refusal or not-found rendered by one of
# them. Non-editor responses keep Rails' default caching headers.
module EditorCacheControl
  extend ActiveSupport::Concern

  class_methods do
    def no_store_for_editors(**options)
      before_action :mark_no_store_for_editor, **options
    end
  end

  private

  def mark_no_store_for_editor
    response.headers['Cache-Control'] = 'private, no-store' if current_user&.editor?
  end
end
