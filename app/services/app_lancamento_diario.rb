# Efetiva no i-Diário o lançamento que o app já validou na lotação do i-Educar.
# Chamada usa o mesmo criador da API de frequência. Nota só entra numa avaliação
# que já existe na etapa — o app não cria avaliação.
class AppLancamentoDiario
  def initialize(params)
    @params = params
  end

  def call
    case @params[:tipo].to_s
    when 'chamada'
      chamada
    when 'notas'
      notas
    else
      { ok: false, message: 'Tipo de lançamento sem efetivação no diário.' }
    end
  end

  private

  def chamada
    classroom = Classroom.find_by(api_code: @params[:turma_id].to_s)
    return { ok: false, message: 'Turma não sincronizada no i-Diário.' } if classroom.nil?

    teacher = Teacher.find_by(api_code: @params[:teacher_id].to_s)
    return { ok: false, message: 'Servidor não sincronizado no i-Diário.' } if teacher.nil?

    discipline = disciplina_por_api(@params[:discipline_id])
    definer = FrequencyTypeDefiner.new(classroom, teacher, year: classroom.year)
    definer.define!
    geral = definer.frequency_type == FrequencyTypes::GENERAL
    if !geral && discipline.nil?
      return { ok: false, message: 'A frequência desta turma é por componente. Informe o componente.' }
    end

    unless vinculo?(teacher, classroom, geral ? nil : discipline)
      return { ok: false, message: 'Professor sem vínculo desta turma no diário.' }
    end

    discipline_id = geral ? nil : discipline.id
    period = TeacherPeriodFetcher.new(teacher.id, classroom.id, discipline_id).teacher_period
    class_number = geral ? nil : (@params[:class_number].presence || 1)
    lancamentos = Array(@params[:lancamentos])
    aplicados = []
    erros = []
    ultima = nil

    lancamentos.each do |linha|
      student = Student.find_by(api_code: linha[:aluno_id].to_s)
      if student.nil?
        erros << "Aluno #{linha[:aluno_id]} não sincronizado no i-Diário."
        next
      end

      creator = DailyFrequenciesCreator.new(
        unity_id: classroom.unity_id,
        classroom_id: classroom.id,
        frequency_date: @params[:data],
        class_numbers: [class_number],
        discipline_id: discipline_id,
        school_calendar: CurrentSchoolCalendarFetcher.new(classroom.unity, classroom).fetch,
        period: period,
        owner_teacher_id: teacher.id
      )
      creator.find_or_create!
      daily_frequency = creator.daily_frequencies[0]
      if daily_frequency.nil?
        erros << "Não foi possível abrir a frequência do aluno #{linha[:aluno_id]}."
        next
      end

      registro = DailyFrequencyStudent.find_or_initialize_by(
        daily_frequency_id: daily_frequency.id,
        student_id: student.id
      )
      if registro.absence_justification_student_id.present?
        registro.present = false
      else
        registro.present = ActiveRecord::Type::Boolean.new.cast(linha[:presente])
      end
      registro.active = registro.enrolled_in_classroom?
      registro.save!
      aplicados << student.api_code
      ultima = daily_frequency
    end

    if aplicados.any? && ultima && Entity.current
      UniqueDailyFrequencyStudentsCreator.call_worker(
        Entity.current.id,
        ultima.classroom_id,
        ultima.frequency_date,
        teacher.id
      )
      AutomaticAbsencePostingEnqueuer.call(
        entity_id: Entity.current.id,
        classroom_id: ultima.classroom_id,
        frequency_dates: [ultima.frequency_date],
        teacher_id: teacher.id
      )
    end

    if aplicados.empty?
      return { ok: false, message: erros.first || 'Nenhum aluno efetivado na chamada.' }
    end

    {
      ok: true,
      message: erros.empty? ? 'Chamada efetivada no diário.' : "Chamada efetivada. #{erros.first}",
      alunos: aplicados,
      avisos: erros
    }
  end

  def notas
    classroom = Classroom.find_by(api_code: @params[:turma_id].to_s)
    return { ok: false, message: 'Turma não sincronizada no i-Diário.' } if classroom.nil?

    teacher = Teacher.find_by(api_code: @params[:teacher_id].to_s)
    return { ok: false, message: 'Servidor não sincronizado no i-Diário.' } if teacher.nil?

    discipline = disciplina_por_api(@params[:componente_id])
    return { ok: false, message: 'Componente não sincronizado no i-Diário.' } if discipline.nil?

    unless vinculo?(teacher, classroom, discipline)
      return { ok: false, message: 'Professor sem vínculo deste componente no diário.' }
    end

    step = StepsFetcher.new(classroom).step(@params[:etapa])
    return { ok: false, message: 'Etapa não encontrada no calendário do diário.' } if step.nil?

    avaliations = Avaliation.by_classroom_id(classroom.id)
                             .by_discipline_id(discipline.id)
                             .by_test_date_between(step.start_at, step.end_at)
                             .to_a
    if avaliations.empty?
      return { ok: false, message: 'Não há avaliação desta etapa no diário. Lance a avaliação na versão web antes de enviar a nota.' }
    end
    if avaliations.size > 1
      return { ok: false, message: 'Há mais de uma avaliação nesta etapa. A nota do app só entra quando a etapa tem uma avaliação.' }
    end

    avaliation = avaliations.first
    daily_note = DailyNote.find_or_initialize_by(avaliation_id: avaliation.id)
    daily_note.save! if daily_note.new_record?

    aplicados = []
    erros = []
    Array(@params[:lancamentos]).each do |linha|
      student = Student.find_by(api_code: linha[:aluno_id].to_s)
      if student.nil?
        erros << "Aluno #{linha[:aluno_id]} não sincronizado no i-Diário."
        next
      end

      registro = DailyNoteStudent.find_or_initialize_by(daily_note_id: daily_note.id, student_id: student.id)
      registro.note = linha[:nota]
      registro.active = true
      registro.save!
      aplicados << student.api_code
    rescue ActiveRecord::RecordInvalid => e
      erros << e.record.errors.full_messages.to_sentence
    end

    if aplicados.empty?
      return { ok: false, message: erros.first || 'Nenhuma nota efetivada no diário.' }
    end

    {
      ok: true,
      message: erros.empty? ? 'Nota efetivada no diário.' : "Nota efetivada. #{erros.first}",
      alunos: aplicados,
      avisos: erros
    }
  end

  def disciplina_por_api(api_code)
    return if api_code.blank?

    Discipline.find_by(api_code: api_code.to_s)
  end

  def vinculo?(teacher, classroom, discipline)
    scope = TeacherDisciplineClassroom.where(teacher_id: teacher.id, classroom_id: classroom.id, active: true)
    scope = scope.where(discipline_id: discipline.id) if discipline
    scope.exists?
  end

end
