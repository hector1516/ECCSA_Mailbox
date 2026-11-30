-- ─────────────────────────────────────────────────────────────────────────────
-- Migración 0059 — Reglas con límite/expiración y avisos de WhatsApp
-- Fecha: 2026-11-30
--
-- POR QUÉ
-- Las reglas de `HUB_MailboxReglas` ya filtran y actúan sobre el correo, pero no
-- tenían forma de decir "solo la próxima vez" ni de caducar solas: una regla
-- temporal (por ejemplo, reenviar los correos de un proveedor mientras dura una
-- campaña) se quedaba activa para siempre y había que apagarla a mano.
--
-- `LimiteEjecuciones` acota cuántas veces puede dispararse la regla (1 = solo
-- el próximo correo; NULL = sin límite) y `Expira` fija una fecha tras la cual
-- la regla deja de aplicar aunque siga marcada como activa.
--
-- `AdjuntosPdf` y `ResumenIa` son las dos opciones que necesita el aviso por
-- WhatsApp: mandar los adjuntos en PDF y/o un resumen redactado por IA. Van en
-- la regla para que cada una decida su formato.
--
-- `HUB_MailboxAvisosWa` es el registro de los avisos que el worker manda por
-- WhatsApp. Es una cola con estado: el worker la recorre por `Estado`/`Creado`,
-- reintenta con `Intentos` y guarda el motivo del fallo en `Detalle`. La clave
-- única (IdRegla, IdMensaje) evita avisar dos veces del mismo correo.
--
-- Aditiva e idempotente.
-- ─────────────────────────────────────────────────────────────────────────────

-- ── 1. Nuevas columnas de HUB_MailboxReglas ──────────────────────────────────
-- Columnas nuevas AL FINAL: el worker y el HUB leen por posición en algunas
-- consultas y meter una columna en medio desplaza los índices.
IF COL_LENGTH('dbo.HUB_MailboxReglas', 'LimiteEjecuciones') IS NULL
BEGIN
    ALTER TABLE dbo.HUB_MailboxReglas ADD LimiteEjecuciones INT NULL;
END
GO

IF COL_LENGTH('dbo.HUB_MailboxReglas', 'Expira') IS NULL
BEGIN
    ALTER TABLE dbo.HUB_MailboxReglas ADD Expira DATETIME NULL;
END
GO

IF COL_LENGTH('dbo.HUB_MailboxReglas', 'AdjuntosPdf') IS NULL
BEGIN
    ALTER TABLE dbo.HUB_MailboxReglas
        ADD AdjuntosPdf BIT NOT NULL
            CONSTRAINT DF_HMR_AdjuntosPdf DEFAULT 1;
END
GO

IF COL_LENGTH('dbo.HUB_MailboxReglas', 'ResumenIa') IS NULL
BEGIN
    ALTER TABLE dbo.HUB_MailboxReglas
        ADD ResumenIa BIT NOT NULL
            CONSTRAINT DF_HMR_ResumenIa DEFAULT 1;
END
GO

-- Índice de reglas que el worker tiene que evaluar: activas de un usuario,
-- ordenadas por caducidad. Filtrado en Activa = 1 para no cargar las apagadas,
-- que con el tiempo son la mayoría.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'IX_MailboxReglas_Activas_Expira'
                 AND object_id = OBJECT_ID('dbo.HUB_MailboxReglas'))
BEGIN
    CREATE INDEX IX_MailboxReglas_Activas_Expira
        ON dbo.HUB_MailboxReglas (IdUsuario, Expira)
        WHERE Activa = 1;
END
GO

-- ── 2. Avisos de WhatsApp ────────────────────────────────────────────────────
-- Una fila por aviso. No lleva FK a la regla ni al mensaje: borrar una regla
-- no debe borrar el historial de lo que ya se avisó, y el mensaje puede salir
-- del índice por retención.
IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE name = 'HUB_MailboxAvisosWa')
BEGIN
    CREATE TABLE dbo.HUB_MailboxAvisosWa (
        Id          BIGINT IDENTITY(1,1) PRIMARY KEY,

        -- Regla que disparó el aviso.
        IdRegla     INT          NOT NULL,
        -- Correo que originó el aviso (HUB_MailboxMensajes.Id).
        IdMensaje   BIGINT       NOT NULL,
        -- Dueño de la regla, para listar sus avisos sin pasar por la regla.
        IdUsuario   INT          NOT NULL,

        -- PENDIENTE | ENVIADO | ERROR | OMITIDO
        Estado      VARCHAR(20)  NOT NULL
            CONSTRAINT DF_HMAW_Estado DEFAULT 'PENDIENTE',
        -- Reintentos consumidos por el worker.
        Intentos    INT          NOT NULL
            CONSTRAINT DF_HMAW_Intentos DEFAULT 0,
        -- Motivo del último fallo u omisión (400 caracteres bastan).
        Detalle     NVARCHAR(400) NULL,

        Creado      DATETIME     NOT NULL
            CONSTRAINT DF_HMAW_Creado DEFAULT GETDATE(),
        Enviado     DATETIME     NULL,

        -- Un correo no se avisa dos veces por la misma regla. Si el worker
        -- reprocesa un ciclo, el INSERT choca y no se duplica el mensaje.
        CONSTRAINT UQ_MailboxAvisosWa_ReglaMensaje
            UNIQUE (IdRegla, IdMensaje)
    );

    -- El worker busca pendientes en orden de llegada: cubre el barrido de la
    -- cola y el conteo por estado del panel.
    CREATE INDEX IX_MailboxAvisosWa_Estado_Creado
        ON dbo.HUB_MailboxAvisosWa (Estado, Creado);

    PRINT 'HUB_MailboxAvisosWa creada';
END
ELSE
    PRINT 'HUB_MailboxAvisosWa ya existe';
GO
