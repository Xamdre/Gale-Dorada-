# Checkout, pagos y calendario — Gale Dorada

## Decisiones confirmadas

- La compra será como invitado: no se exigirá crear una cuenta.
- El formulario solicitará nombres, apellidos, teléfono y dirección de entrega.
- La ciudad será un dato obligatorio para poder calcular y gestionar el envío; el departamento queda disponible como dato adicional.
- El pago se inicia inmediatamente al confirmar el carrito.
- Un pedido no se considera pagado ni confirmado hasta que el backend verifique el resultado aprobado de Wompi.
- El evento del calendario conservará la fecha y hora originales de creación del pedido (`orders.created_at`), no la hora posterior en que llegue la confirmación del pago.

## Modelo de datos añadido

La migración `202611300001_checkout_payments_calendar.sql` amplía el esquema existente sin reemplazar las tablas actuales:

| Tabla | Responsabilidad |
|---|---|
| `orders` | Datos de contacto y entrega, subtotal, envío, total, proveedor y estado del pago, fecha de pago y estado de sincronización |
| `order_items` | Copia del nombre, precio unitario, cantidad y total de cada producto al momento de la compra |
| `payment_transactions` | Uno o varios intentos de pago por pedido; permite reintentos sin sobrescribir el historial |
| `payment_webhook_events` | Registro mínimo de eventos recibidos, con clave única para procesarlos de forma idempotente; no almacena el cuerpo completo del webhook |
| `calendar_sync_jobs` | Cola de trabajos de Google Calendar, con un solo trabajo por pedido y un ID de evento determinista |

La migración incorpora un trigger: cuando `orders.payment_status` cambia a `approved`, crea una tarea de calendario una sola vez. El trabajo se ejecutará desde el backend; el trigger no llama directamente a Google.

## Flujo que debe implementar el backend

1. **Crear pedido pendiente.** Recibir los datos de entrega y los identificadores/cantidades del carrito. Volver a consultar en la base de datos los productos, precios, publicación y existencias. Nunca confiar en el precio o total enviado por el navegador.
2. **Calcular el total.** Calcular subtotal y envío en el servidor, guardar una copia de cada línea del pedido y crear el pedido con estado `pending_payment`. Reservar existencias de forma atómica para evitar vender la misma unidad a dos clientes.
3. **Crear el intento Wompi.** Generar una referencia única y guardar el intento en `payment_transactions`. Para COP, convertir el total en pesos a la unidad `amount_in_cents` que espera Wompi. La transacción nace como `PENDING`.
4. **Verificar el webhook.** El endpoint HTTPS debe validar la firma usando exactamente las propiedades enumeradas en `signature.properties`, en el orden recibido, más el timestamp y el secreto de eventos. Debe comparar también referencia, importe y moneda con el pedido guardado. La clave privada y el secreto de eventos permanecen solo en el servidor.
5. **Aplicar el resultado una sola vez.** Registrar el evento con una clave única. Solo `APPROVED` permite marcar `payment_status = 'approved'`, cambiar el pedido a `paid` y guardar `paid_at`. `PENDING`, `DECLINED`, `VOIDED` y `ERROR` no confirman la venta. Un evento repetido no debe volver a descontar inventario ni duplicar tareas.
6. **Sincronizar calendario.** Un trabajador del backend toma la tarea pendiente, crea el evento usando `orders.created_at` y la zona `America/Bogota`, y guarda el ID devuelto. Si reintenta después de un timeout, reutiliza el mismo `event_id`; si Google informa que ya existe, verifica el evento y marca la tarea como sincronizada.
7. **Mostrar el resultado.** La página de retorno del navegador solo muestra el resultado. No es la autoridad para marcar un pedido como pagado; la confirmación procede del webhook verificado y/o de una consulta servidor-a-servidor autenticada.

## Estados y reglas

- Pedido recién creado: `pending_payment`.
- Pago aprobado y verificado: `paid`.
- Pago aún procesándose: permanece pendiente; la interfaz muestra “Estamos verificando tu pago”.
- Pago rechazado, anulado o con error: no se crea evento de calendario y se libera la reserva de inventario según la lógica del backend.
- Pedido pagado: se agrega al calendario interno mediante la consulta de pedidos pagados y se encola la sincronización externa.
- La sincronización externa puede fallar temporalmente sin borrar ni perder el pedido; se reintenta desde la cola.

## Criterios de aceptación antes de habilitar ventas

- El navegador no puede alterar precios, totales ni estados de pago.
- Dos compras simultáneas no pueden consumir más existencias que las disponibles.
- Un webhook con firma incorrecta se rechaza.
- Un webhook duplicado no duplica efectos.
- Un pago pendiente o rechazado nunca aparece como venta pagada.
- Un pedido aprobado genera una sola tarea de Google Calendar.
- El evento utiliza la fecha/hora de `orders.created_at`, incluso si el pago se aprueba después.
- Los secretos de Wompi y Google no aparecen en variables `NEXT_PUBLIC_*`, el repositorio ni el código del navegador.

## Pendientes de implementación

Esta migración prepara la persistencia y la cola; todavía no habilita compras reales. Faltan el endpoint de creación de pedidos, la reserva/liberación transaccional de inventario, la creación del intento Wompi, el webhook verificado, el trabajador de Google Calendar y las pruebas en sandbox. La migración está en una rama de trabajo y todavía no se ha ejecutado en el proyecto Supabase.

## Documentación oficial consultada

- Wompi Colombia — [Eventos y validación de firma](https://docs.wompi.co/docs/colombia/eventos/).
- Wompi Colombia — [Transacciones y estados](https://docs.wompi.co/docs/colombia/transacciones/).
- Google Calendar API — [Crear eventos e IDs personalizados](https://developers.google.com/workspace/calendar/api/guides/create-events).
