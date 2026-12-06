-- Base de Datos II - Logística corporativa
-- PostgreSQL 11 o superior.
-- Ejecutar sobre las tablas y los datos del ejercicio anterior.

-- PARTE I - Tuning de consultas

-- Consulta original: medir cinco veces antes de crear los índices.
ANALYZE cliente_corp;
ANALYZE pedido_logistica;
ANALYZE historico_entrega;

EXPLAIN (ANALYZE TRUE, SUMMARY TRUE)
SELECT c.nome_razao,
       c.estado,
       SUM(p.valor_frete) AS total_gasto_frete,
       COUNT(h.id_historico) AS total_extravios
FROM cliente_corp c
JOIN pedido_logistica p ON c.id_cliente = p.id_cliente
JOIN historico_entrega h ON p.id_pedido = h.id_pedido
WHERE EXTRACT(YEAR FROM p.data_postagem) = 2025
  AND h.status = 'Extraviado'
GROUP BY c.nome_razao, c.estado
ORDER BY total_gasto_frete DESC
LIMIT 50;

-- Índice compuesto para el rango de fechas y las columnas de la consulta.
CREATE INDEX IF NOT EXISTS idx_pedido_fecha_id
    ON pedido_logistica USING btree (data_postagem, id_pedido)
    INCLUDE (id_cliente, valor_frete);

-- Índice parcial: solo incluye los históricos extraviados.
CREATE INDEX IF NOT EXISTS idx_historico_extraviado
    ON historico_entrega USING btree (id_pedido, id_historico)
    WHERE status = 'Extraviado';

ANALYZE pedido_logistica;
ANALYZE historico_entrega;

-- Consulta refactorizada: medir cinco veces después de crear los índices.
-- Quitar EXPLAIN para ver el resultado del SELECT.
EXPLAIN (ANALYZE TRUE, SUMMARY TRUE)
SELECT c.nome_razao,
       c.estado,
       SUM(p.valor_frete) AS total_gasto_frete,
       COUNT(h.id_historico) AS total_extravios
FROM cliente_corp c
JOIN pedido_logistica p ON c.id_cliente = p.id_cliente
JOIN historico_entrega h ON p.id_pedido = h.id_pedido
WHERE p.data_postagem >= '2025-01-01'::TIMESTAMP
  AND p.data_postagem <  '2026-01-01'::TIMESTAMP
  AND h.status = 'Extraviado'
GROUP BY c.nome_razao, c.estado
ORDER BY total_gasto_frete DESC
LIMIT 50;

-- Se mantiene el ORDER BY del enunciado para comparar la misma consulta.
-- Si se quiere ordenar por cantidad de extravíos, usar ORDER BY total_extravios DESC.
-- La suma del flete original también se mantiene: se suma por cada histórico coincidente.

-- Informe de tuning
-- Pruebas realizadas en DB Fiddle con 20.000 clientes, 100.000 pedidos
-- y 300.000 históricos. De los pedidos, 50.760 corresponden a 2025.
-- Para generar los datos se usó SETSEED(0.5) y TIMESTAMP '2026-07-01'
-- como fecha de referencia en lugar de NOW().
--
-- ANTES
-- Cost: 11562.60..11562.73
-- cliente_corp: Index Scan (cliente_corp_pkey).
-- pedido_logistica: Seq Scan.
-- historico_entrega: Seq Scan.
--
-- DESPUÉS
-- Cost: 13713.19..13713.32
-- cliente_corp: Seq Scan.
-- pedido_logistica: Seq Scan.
-- historico_entrega: Bitmap Index Scan (idx_historico_extraviado)
-- y Bitmap Heap Scan.
--
-- Execution Time (ms)
-- Ejecución     Antes       Después
--     1         515.800     336.500
--     2         561.500     421.900
--     3         567.700     369.500
--     4         467.000     581.100
--     5         485.400     498.200
-- Promedio      519.480     441.440
--
-- Planning Time promedio: 2.960 ms antes y 2.620 ms después.
-- El tiempo medio bajó 78.040 ms (15.02 %), aunque las dos últimas
-- ejecuciones optimizadas fueron más lentas que las originales.
-- El costo total estimado subió de 11562.73 a 13713.32 (18.60 %).
-- Los costos y scans se tomaron del primer plan original y del quinto optimizado.
--
-- Justificación de los índices y del plan obtenido:
-- Al aplicar EXTRACT sobre data_postagem, el índice B-Tree de esa columna
-- no puede utilizarse directamente para buscar el rango de fechas.
-- Con el nuevo WHERE se puede hacer esa búsqueda sin aplicar funciones a la columna.
-- El índice compuesto incluye id_pedido para el JOIN, además de id_cliente
-- y valor_frete mediante INCLUDE, para permitir un posible Index Only Scan.
-- En esta prueba no se utilizó: el 50.76 % de los pedidos pertenece a 2025
-- y PostgreSQL prefirió recorrer la tabla con Seq Scan.
--
-- El índice parcial sí se utilizó. El Bitmap Index Scan encontró los 60.061
-- históricos extraviados y el Bitmap Heap Scan accedió a las páginas de la tabla.
-- Antes se recorrían los 300.000 históricos con Seq Scan.
--
-- Con el WHERE original se estimaron 500 pedidos de 2025 y con el nuevo
-- se estimaron 51.050, frente a los 50.760 reales. En el JOIN de pedidos
-- e históricos se pasó de 298 a 30.288 filas estimadas (30.690 reales).
-- El optimizador eligió Hash Join para unir los clientes, en lugar de
-- realizar 30.690 búsquedas por clave primaria mediante Nested Loop.
-- El aumento del costo se explica en parte por la estimación de más filas.
-- El Cost no representa milisegundos. En la prueba el tiempo medio bajó,
-- pero no se comprobó que los índices elegidos tengan el menor costo posible.
-- Ambos planes devolvieron 50 filas y procesaron 14.280 grupos.

-- PARTE II - Concurrencia y control transaccional

-- Índice para consultar el último estado de un pedido.
CREATE INDEX IF NOT EXISTS idx_historico_ultimo_estado
    ON historico_entrega USING btree
    (id_pedido, data_atualizacao DESC, id_historico DESC);

CREATE OR REPLACE PROCEDURE sp_cancelar_pedido(p_id_pedido INT)
LANGUAGE plpgsql AS $$
DECLARE
    v_id_pedido INT;
    v_ultimo_status VARCHAR(50);
    v_ultima_fecha TIMESTAMP;
BEGIN
    -- Bloquear el pedido antes de consultar el histórico.
    SELECT p.id_pedido INTO v_id_pedido
    FROM pedido_logistica p
    WHERE p.id_pedido = p_id_pedido
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'El pedido % no existe.', p_id_pedido;
    END IF;

    -- En caso de empate de fechas, se toma el histórico con mayor ID.
    SELECT h.status, h.data_atualizacao
    INTO v_ultimo_status, v_ultima_fecha
    FROM historico_entrega h
    WHERE h.id_pedido = p_id_pedido
    ORDER BY h.data_atualizacao DESC, h.id_historico DESC
    LIMIT 1;

    IF v_ultimo_status IN ('Entregue', 'Cancelado') THEN
        RAISE EXCEPTION 'El pedido % ya se encuentra en estado %.',
            p_id_pedido, v_ultimo_status;
    END IF;

    UPDATE pedido_logistica
    SET valor_frete = 0.00
    WHERE id_pedido = p_id_pedido;

    -- Algunos históricos de prueba pueden tener fechas futuras.
    -- Se asegura que la cancelación quede como último estado.
    INSERT INTO historico_entrega (
        id_pedido, status, data_atualizacao, observacao
    )
    VALUES (
        p_id_pedido,
        'Cancelado',
        GREATEST(clock_timestamp()::TIMESTAMP,
                 v_ultima_fecha + INTERVAL '1 microsecond'),
        'Cancelación realizada mediante la SP sp_cancelar_pedido.'
    );

    RAISE NOTICE 'El pedido % fue cancelado correctamente.', p_id_pedido;
END;
$$;

-- Con READ COMMITTED, si dos llamadas intentan cancelar el mismo pedido,
-- la segunda espera el bloqueo. Cuando la primera confirma sus cambios,
-- la segunda consulta el histórico y encuentra el estado Cancelado.
-- El UPDATE y el INSERT se ejecutan en la misma transacción. Si ocurre
-- un error, no se confirman los cambios de la llamada.
-- No se incluye COMMIT en la procedure para poder llamarla dentro de una
-- transacción. Las demás rutinas que cambien estados deben usar el mismo bloqueo.

-- PRUEBA 1 - Pedido válido
-- Ejecutar ambas pruebas en orden. Usar una base de prueba sin los IDs -1.
-- La transacción permite eliminar los datos de prueba al terminar.
BEGIN ISOLATION LEVEL READ COMMITTED;

INSERT INTO cliente_corp (id_cliente, cpf_cnpj, nome_razao, estado)
VALUES (-1, '99999999999', 'Cliente de prueba', 'RS');

INSERT INTO pedido_logistica (
    id_pedido, id_cliente, valor_frete, data_postagem, cidade_destino
)
VALUES (-1, -1, 150.00, NOW(), 'Rivera');

INSERT INTO historico_entrega (id_pedido, status, data_atualizacao, observacao)
VALUES (-1, 'Postado', NOW(), 'Pedido generado para realizar las pruebas.');

SELECT p.id_pedido, p.valor_frete, h.status, h.observacao
FROM pedido_logistica p
JOIN historico_entrega h ON p.id_pedido = h.id_pedido
WHERE p.id_pedido = -1;

CALL sp_cancelar_pedido(-1);

SELECT p.id_pedido, p.valor_frete, h.status, h.observacao
FROM pedido_logistica p
JOIN historico_entrega h ON p.id_pedido = h.id_pedido
WHERE p.id_pedido = -1
ORDER BY h.data_atualizacao DESC, h.id_historico DESC;

-- Resultado de la prueba manual:
-- id_pedido | valor_frete | status
-- -1        | 0.00        | Cancelado
-- -1        | 0.00        | Postado

-- PRUEBA 2 - Pedido ya cancelado
-- Se utiliza el pedido de la prueba anterior.
-- En DB Fiddle se ejecutó CALL sp_cancelar_pedido(-1) y devolvió el error esperado.
-- Se captura el error para poder continuar con el SELECT de verificación.
DO $$
BEGIN
    BEGIN
        CALL sp_cancelar_pedido(-1);
        RAISE EXCEPTION 'La segunda cancelación no fue rechazada.';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'El pedido -1 ya se encuentra en estado Cancelado.' THEN
            RAISE;
        END IF;
        RAISE NOTICE 'Error esperado: %', SQLERRM;
    END;
END;
$$;

SELECT p.id_pedido,
       p.valor_frete,
       COUNT(h.id_historico) AS total_historicos,
       COUNT(CASE WHEN h.status = 'Cancelado' THEN 1 END) AS total_cancelaciones
FROM pedido_logistica p
JOIN historico_entrega h ON p.id_pedido = h.id_pedido
WHERE p.id_pedido = -1
GROUP BY p.id_pedido, p.valor_frete;

-- Resultado de la prueba manual:
-- id_pedido | valor_frete | total_historicos | total_cancelaciones
-- -1        | 0.00        | 2                | 1
-- No se duplicó el histórico de cancelación.
-- El bloque DO y el ROLLBACK se agregaron para ejecutar las pruebas juntas.
ROLLBACK;

-- Las pruebas realizadas fueron consecutivas, no simultáneas.
-- Para probar el bloqueo en dos sesiones, elegir un pedido válido:
-- Sesión A: BEGIN; CALL sp_cancelar_pedido(123); (sin confirmar)
-- Sesión B: BEGIN; CALL sp_cancelar_pedido(123); (queda esperando)
-- Sesión A: COMMIT;
-- Sesión B: debe recibir el error de estado Cancelado. Ejecutar ROLLBACK.
-- Sustituir 123 por el ID del pedido elegido. Esta prueba no se realizó.
