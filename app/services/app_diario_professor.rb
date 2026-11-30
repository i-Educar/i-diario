# Consulta e gravação do diário do professor com as mesmas validações da tela web:
# avaliação até o limite de pontos da etapa, nota na avaliação escolhida, conteúdo
# ministrado e parecer descritivo só quando a regra de avaliação permite.
class AppDiarioProfessor
  def initialize(params)
    @params = params
  end

  def contexto
    base = resolver
    return base unless base[:ok]

    classroom = base[:classroom]
    teacher = base[:teacher]
    discipline = base[:discipline]
    step = base[:step]
    settings = test_settings(classroom)
    setting = settings.first
    avaliations = avaliacoes_da_etapa(classroom, discipline, step)
    instrumentos = instrumentos_disponiveis(settings, classroom, discipline, step)
    usados = avaliations.sum { |avaliation| avaliation.weight.to_f }
    limite = setting&.maximum_score.to_f
    exige_peso = exige_peso?(setting)
    restantes = (limite - usados).round(2)

    {
      ok: true,
      componentes: componentes(teacher, classroom),
      etapas: etapas(classroom),
      componente_id: discipline.api_code,
      etapa: step.step_number,
      pontos_etapa: limite,
      pontos_usados: usados.round(2),
      pontos_restantes: [restantes, 0].max,
      exige_peso: exige_peso,
      pode_criar_avaliacao: pode_criar?(setting, restantes, instrumentos),
      instrumentos: instrumentos,
      avaliacoes: avaliations.map { |avaliation| avaliacao_json(avaliation) },
      alunos: alunos(classroom),
      parecer: parecer_regra(classroom),
      pareceres: pareceres_da_etapa(classroom, discipline, step, base[:opinion_type]),
      conteudos: conteudos(base[:teacher], classroom, discipline),
      exige_atividades: exige_atividades?
    }
  end

  def criar_avaliacao
    base = resolver
    return base unless base[:ok]

    classroom = base[:classroom]
    discipline = base[:discipline]
    step = base[:step]
    settings = test_settings(classroom)
    return { ok: false, message: 'Não há configuração de avaliação para o ano desta turma.' } if settings.empty?

    test = instrumento(settings)
    setting = test&.test_setting || settings.first
    usados = avaliacoes_da_etapa(classroom, discipline, step).sum { |avaliation| avaliation.weight.to_f }
    restantes = setting.maximum_score.to_f - usados
    if exige_peso?(setting) && restantes <= 0
      return { ok: false, message: "A etapa já atingiu o limite de #{setting.maximum_score} pontos." }
    end

    avaliation = Avaliation.new(
      classroom: classroom,
      discipline: discipline,
      school_calendar: CurrentSchoolCalendarFetcher.new(classroom.unity, classroom).fetch,
      test_setting: setting,
      test_setting_test: test,
      test_date: @params[:data],
      description: descricao(test),
      weight: peso(test, setting),
      grade_ids: classroom.grade_ids,
      teacher_id: base[:teacher].id
    )

    if avaliation.school_calendar.blank?
      return { ok: false, message: 'Calendário escolar não encontrado para a turma.' }
    end
    if setting.sum_calculation_type? && test.nil?
      return { ok: false, message: 'Escolha o instrumento de avaliação da etapa.' }
    end
    if exige_peso?(setting) && avaliation.weight.to_f > restantes
      return { ok: false, message: "Os pontos não podem passar de #{restantes.round(2)}, que ainda cabem na etapa." }
    end

    if avaliation.save
      { ok: true, message: 'Avaliação criada.', avaliacao: avaliacao_json(avaliation) }
    else
      { ok: false, message: avaliation.errors.full_messages.to_sentence }
    end
  end

  def lancar_notas
    base = resolver
    return base unless base[:ok]

    avaliation = Avaliation.find_by(
      id: @params[:avaliacao_id],
      classroom_id: base[:classroom].id,
      discipline_id: base[:discipline].id
    )
    return { ok: false, message: 'Avaliação não encontrada nesta turma e componente.' } if avaliation.nil?

    daily_note = DailyNote.find_or_initialize_by(avaliation_id: avaliation.id)
    daily_note.save! if daily_note.new_record?

    erros = []
    aplicados = 0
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
      aplicados += 1
    rescue ActiveRecord::RecordInvalid => e
      erros << e.record.errors.full_messages.to_sentence
    end

    return { ok: false, message: erros.first || 'Nenhuma nota lançada.' } if aplicados.zero?

    { ok: true, message: erros.empty? ? 'Notas lançadas.' : "Notas lançadas. #{erros.first}", avisos: erros }
  end

  def lancar_conteudo
    base = resolver
    return base unless base[:ok]

    texto = @params[:conteudo].to_s.strip
    return { ok: false, message: 'Informe o conteúdo ministrado.' } if texto.blank?

    record = ContentRecord.new(
      teacher: base[:teacher],
      classroom: base[:classroom],
      record_date: @params[:data],
      origin: OriginTypes::API_V2,
      creator_type: 'discipline_content_record',
      daily_activities_record: @params[:atividades]
    )
    record.build_discipline_content_record(discipline_id: base[:discipline].id, teacher_id: base[:teacher].id)
    content = Content.find_or_create_by_description!(texto)
    record.content_ids = [content.id]

    if record.save
      { ok: true, message: 'Conteúdo ministrado registrado.' }
    else
      { ok: false, message: record.errors.full_messages.to_sentence }
    end
  end

  def lancar_parecer
    base = resolver
    return base unless base[:ok]

    regra = parecer_regra(base[:classroom])
    unless regra[:permitido]
      return { ok: false, message: 'A regra de avaliação desta turma não permite relatório descritivo.' }
    end

    exam = DescriptiveExam.find_or_initialize_by(
      classroom_id: base[:classroom].id,
      discipline_id: regra[:por_componente] ? base[:discipline].id : nil,
      step_number: base[:step].step_number,
      opinion_type: regra[:tipo]
    )
    exam.step_id = base[:step].id
    exam.teacher_id = base[:teacher].id
    exam.recorded_at ||= Date.current

    Array(@params[:lancamentos]).each do |linha|
      student = Student.find_by(api_code: linha[:aluno_id].to_s)
      next if student.nil?

      registro = exam.students.find { |item| item.student_id == student.id } || exam.students.build(student_id: student.id)
      registro.value = linha[:texto].to_s
    end

    if exam.save
      { ok: true, message: 'Relatório descritivo registrado.' }
    else
      { ok: false, message: exam.errors.full_messages.to_sentence }
    end
  end

  private

  def resolver
    classroom = Classroom.find_by(api_code: @params[:turma_id].to_s)
    return { ok: false, message: 'Turma não sincronizada no i-Diário.' } if classroom.nil?

    teacher = Teacher.find_by(api_code: @params[:teacher_id].to_s)
    return { ok: false, message: 'Servidor não sincronizado no i-Diário.' } if teacher.nil?

    discipline = disciplina(teacher, classroom)
    return { ok: false, message: 'Componente não vinculado a este professor na turma.' } if discipline.nil?

    step = StepsFetcher.new(classroom).step(@params[:etapa].presence || primeira_etapa(classroom))
    return { ok: false, message: 'Etapa não encontrada no calendário do diário.' } if step.nil?

    { ok: true, classroom: classroom, teacher: teacher, discipline: discipline, step: step }
  end

  def disciplina(teacher, classroom)
    vinculos = TeacherDisciplineClassroom.where(teacher_id: teacher.id, classroom_id: classroom.id, active: true)
    if @params[:componente_id].present?
      vinculo = vinculos.find_by(discipline_id: Discipline.where(api_code: @params[:componente_id].to_s).select(:id))
      return vinculo&.discipline
    end

    vinculos.first&.discipline
  end

  def componentes(teacher, classroom)
    TeacherDisciplineClassroom.where(teacher_id: teacher.id, classroom_id: classroom.id, active: true)
                              .includes(:discipline)
                              .map { |vinculo| { id: vinculo.discipline.api_code, nome: vinculo.discipline.description } }
                              .uniq { |item| item[:id] }
  end

  def etapas(classroom)
    StepsFetcher.new(classroom).steps.map do |step|
      { numero: step.step_number, inicio: step.start_at, fim: step.end_at }
    end
  end

  def primeira_etapa(classroom)
    StepsFetcher.new(classroom).steps.first&.step_number
  end

  def test_settings(classroom)
    year_test_setting = TestSetting.where(year: classroom.year)
    relacao = year_test_setting.where(exam_setting_type: ExamSettingTypes::GENERAL_BY_SCHOOL)
                               .by_unities(classroom.unity_id)
                               .where("grades && ARRAY[?]::integer[] OR grades = '{}'", classroom.grade_ids)
                               .presence ||
              year_test_setting.where(exam_setting_type: ExamSettingTypes::GENERAL).presence ||
              year_test_setting.where(exam_setting_type: ExamSettingTypes::BY_SCHOOL_TERM).order(:school_term_type_step_id).presence
    Array(relacao)
  end

  def instrumentos_disponiveis(settings, classroom, discipline, step)
    return [] if settings.empty?

    TestSettingTest.where(test_setting_id: settings.map(&:id)).map do |test|
      usadas = Avaliation.by_classroom_id(classroom.id)
                         .by_discipline_id(discipline.id)
                         .by_test_setting_test_id(test.id)
                         .by_test_date_between(step.start_at, step.end_at)
      usados = usadas.sum { |avaliation| avaliation.weight.to_f }
      disponivel = if test.allow_break_up
                     usados < test.weight.to_f
                   else
                     usadas.none?
                   end
      {
        id: test.id,
        nome: test.description,
        pontos: test.weight.to_f,
        pontos_restantes: [test.weight.to_f - usados, 0].max.round(2),
        permite_dividir: test.allow_break_up,
        disponivel: disponivel
      }
    end
  end

  def instrumento(settings)
    return if @params[:instrumento_id].blank?

    TestSettingTest.where(id: @params[:instrumento_id], test_setting_id: settings.map(&:id)).first
  end

  def avaliacoes_da_etapa(classroom, discipline, step)
    Avaliation.by_classroom_id(classroom.id)
              .by_discipline_id(discipline.id)
              .by_test_date_between(step.start_at, step.end_at)
              .includes(:test_setting, :test_setting_test, daily_notes: { students: :student })
              .order(:test_date)
              .to_a
  end

  def avaliacao_json(avaliation)
    notas = avaliation.daily_notes.flat_map(&:students).map do |registro|
      { aluno_id: registro.student&.api_code, nota: registro.note }
    end
    {
      id: avaliation.id,
      nome: avaliation.to_s,
      data: avaliation.test_date,
      pontos: avaliation.weight,
      nota_maxima: avaliation.test_setting&.maximum_score,
      notas: notas
    }
  end

  def alunos(classroom)
    StudentEnrollment.by_classroom(classroom.id).active.includes(:student).map do |enrollment|
      { id: enrollment.student.api_code, nome: enrollment.student.name }
    end.uniq { |aluno| aluno[:id] }
  end

  def parecer_regra(classroom)
    regras = classroom.classrooms_grades.includes(:exam_rule).map(&:exam_rule).compact
    regra = regras.find(&:allow_descriptive_exam?)
    return { permitido: false, tipo: nil, por_componente: false } if regra.nil?

    {
      permitido: true,
      tipo: regra.opinion_type,
      por_componente: [OpinionTypes::BY_STEP_AND_DISCIPLINE, OpinionTypes::BY_YEAR_AND_DISCIPLINE].include?(regra.opinion_type)
    }
  end

  def pareceres_da_etapa(classroom, discipline, step, _tipo)
    regra = parecer_regra(classroom)
    return [] unless regra[:permitido]

    scope = DescriptiveExam.by_classroom_id(classroom.id).by_step_number(step.step_number).includes(students: :student)
    scope = scope.by_discipline_id(discipline.id) if regra[:por_componente]
    scope.flat_map do |exam|
      exam.students.map do |registro|
        { aluno_id: registro.student.api_code, texto: registro.value }
      end
    end
  end

  def conteudos(teacher, classroom, discipline)
    ContentRecord.by_teacher_id(teacher.id)
                 .where(classroom_id: classroom.id)
                 .joins(:discipline_content_record)
                 .where(discipline_content_records: { discipline_id: discipline.id })
                 .includes(:contents)
                 .order(record_date: :desc)
                 .limit(20)
                 .map do |record|
      { id: record.id, data: record.record_date, conteudo: record.contents.map(&:description).join('; ') }
    end
  end

  def exige_peso?(setting)
    return false if setting.nil?

    setting.arithmetic_and_sum_calculation_type? || setting.tests.any?(&:allow_break_up)
  end

  def pode_criar?(setting, restantes, instrumentos)
    return false if setting.nil?
    return instrumentos.any? { |item| item[:disponivel] } if setting.sum_calculation_type?
    return restantes.positive? if exige_peso?(setting)

    true
  end

  def descricao(test)
    texto = @params[:descricao].to_s.strip
    return texto if texto.present?
    return test.description if test && !test.allow_break_up

    nil
  end

  def peso(test, setting)
    return @params[:pontos] if @params[:pontos].present?
    return test.weight if test && !test.allow_break_up && !setting.arithmetic_and_sum_calculation_type?

    nil
  end

  def exige_atividades?
    config = GeneralConfiguration.current
    config.require_daily_activities_record_always? || config.require_daily_activities_record_on_discipline_content_records?
  end
end
