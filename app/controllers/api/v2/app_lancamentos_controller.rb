module Api
  module V2
    class AppLancamentosController < Api::V2::BaseController
      def create
        resultado = AppLancamentoDiario.new(params).call
        status = resultado[:ok] ? :ok : :unprocessable_entity
        render json: resultado, status: status
      rescue ActiveRecord::RecordInvalid => e
        render json: { ok: false, message: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end
    end
  end
end
