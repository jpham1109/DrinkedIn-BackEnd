# frozen_string_literal: true

class CategoriesController < ApplicationController
  # CategorySerializer#cocktails includes draft ids for an editor. See
  # EditorCacheControl.
  no_store_for_editors
  def index
    @categories = Category.order(:id).includes(:cocktails)
    render json: @categories
  end

  def show
    @category = Category.find(params[:id])
    render json: @category
  end
end
