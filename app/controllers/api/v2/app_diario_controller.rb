module Api
  module V2
    class AppDiarioController < Api::V2::BaseController
      def show
        render json: AppDiarioProfessor.new(params).contexto
      end

      def avaliacoes
        render_resultado(:criar_avaliacao)
      end

      def notas
        render_resultado(:lancar_notas)
      end

      def conteudos
        render_resultado(:lancar_conteudo)
      end

      def pareceres
        render_resultado(:lancar_parecer)
      end

      private

      def render_resultado(acao)
        resultado = AppDiarioProfessor.new(params).public_send(acao)
        render json: resultado, status: resultado[:ok] ? :ok : :unprocessable_entity
      rescue ActiveRecord::RecordInvalid => e
        render json: { ok: false, message: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end
    end
  end
end