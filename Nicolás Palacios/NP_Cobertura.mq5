//+------------------------------------------------------------------+
//|                                                 NP_Cobertura.mq5 |
//|                                                                  |
//|  EA de cobertura por ciclos sobre niveles (soportes y            |
//|  resistencias). Combina la deteccion de senales de NP_Niveles    |
//|  con la operativa sin Stop Loss ni Take Profit de una rejilla.   |
//|                                                                  |
//|  - Compras y ventas sin SL ni TP. El riesgo direccional lo acota |
//|    la cobertura: InpMaxImbalance limita la diferencia entre      |
//|    compras y ventas abiertas.                                    |
//|  - Entrada (InpEntryMode):                                       |
//|      ENTRY_CONFIRMED: al formarse una vela nueva, sobre la vela  |
//|        recien cerrada. Toca el nivel, abre y cierra del lado     |
//|        correcto, su volumen supera el promedio de las N previas  |
//|        y el RSI(14) no lo veta (identico a NP_Niveles).          |
//|      ENTRY_TICK: en cada tick. El precio entra en la zona del    |
//|        nivel, con la vela abierta del lado correcto. Sin vela    |
//|        cerrada ni volumen; el RSI(14) se mantiene.               |
//|  - Una entrada nueva se omite si ya hay una posicion de su misma |
//|    clase abierta a una distancia <= InpMinEntryDistanceAtr (ATR).|
//|  - Cierre: SOLO por trailing stop, sobre una posicion a la vez   |
//|    (la de mayor beneficio flotante que no rompa MaxImbalance).   |
//|    Una posicion de la clase minoritaria no puede cerrarse si eso |
//|    ampliaria la diferencia por encima del maximo permitido.      |
//|  - Ciclos: al alcanzar el beneficio acumulado el objetivo        |
//|    (InpTargetProfitPercent del capital base del ciclo), se       |
//|    cierra todo y comienza un ciclo nuevo con el equity actual.   |
//|                                                                  |
//|  ORIGEN DE LOS NIVELES: soportes y resistencias se calculan      |
//|  internamente (KDE multi-temporalidad, ver CLevelRepository), no |
//|  se leen de objetos del grafico ni de buffers de indicador. Los  |
//|  objetos OBJ_HLINE con prefijo NPCB_ solo los DIBUJAN.           |
//|                                                                  |
//|  Requiere cuenta de cobertura (hedging).                         |
//|  Unica dependencia externa: Trade\Trade.mqh (libreria estandar). |
//+------------------------------------------------------------------+
#property copyright "NP"
#property version   "1.00"

#include <Trade\Trade.mqh>


//==================================================================+
//| SECCION - Tipos: enums y structs compartidos
//==================================================================+

//+------------------------------------------------------------------+
//|                                                       Types.mqh |
//|  Enums y structs compartidos por todo el EA SRMTF               |
//+------------------------------------------------------------------+

//--- Modo de lotaje (sin SL no hay lotaje por % de riesgo)
enum ENUM_LOT_MODE
  {
   LOT_MODE_FIXED,          // Lotaje fijo
   LOT_MODE_DYNAMIC         // Dinámico: capital base del ciclo / capital por lote mínimo
  };

//--- Modo de entrada
enum ENUM_ENTRY_MODE
  {
   ENTRY_CONFIRMED,         // Con confirmación: al cierre de vela (vela señal + volumen + RSI)
   ENTRY_TICK               // Sin confirmación: al tick (toque de la zona + RSI)
  };

//--- Un punto de precio (máximo o mínimo de una vela) usado en el clustering
struct SPricePoint
  {
   double   price;          // High o Low de la vela
   int      barShift;       // antigüedad en velas de su TF (1 = última cerrada)
   bool     isHigh;         // true = máximo, false = mínimo
   double   weight;         // wj: peso por distancia al precio actual (paso 4)
  };

//--- Zona de concentración detectada en UNA temporalidad, antes del ajuste WLS
struct SLevelZone
  {
   ENUM_TIMEFRAMES  timeframe;
   double           center;        // centro de densidad (semilla del cluster, del KDE)
   int              pointIdx[];    // índices dentro del array de puntos de esa TF
   double           atrRef;        // ATR de esa TF (última vela cerrada)
   int              distinctBars;  // velas DISTINTAS que aportaron algún punto a la zona
  };

//--- Nivel ya ajustado, puntuado y listo para fusión/selección
struct SLevel
  {
   double           price;         // L*: resultado del ajuste por mínimos cuadrados ponderados
   double           sigma;         // dispersión residual ponderada, en precio
   double           sigmaAtr;      // sigma normalizada por ATR de esa TF (adimensional)
   double           effTouches;    // N_eff: suma de pesos de los puntos de la zona (uso interno del puntaje)
   int              touchCandles;  // conteo de velas DISTINTAS que tocaron la zona (para mostrar al usuario)
   double           scoreRaw;      // puntaje antes de escalar por temporalidad
   double           score;         // puntaje final tras escalar por TF (menor = mejor)
   ENUM_TIMEFRAMES  timeframe;     // TF de origen (antes de fusionar)
   int              tfMask;        // bitmask de TFs fusionadas (confluencia)
   int              confluence;    // cuántas TFs distintas aportaron al nivel fusionado
   bool             isResistance;  // true = por sobre el precio actual (línea de venta)
  };

//--- Bits del abanico de temporalidades, usados en SLevel.tfMask
#define SRMTF_BIT_M5   1
#define SRMTF_BIT_M15  2
#define SRMTF_BIT_M30  4
#define SRMTF_BIT_H1   8
#define SRMTF_BIT_H4   16
#define SRMTF_BIT_D1   32

//+------------------------------------------------------------------+
//| Mapea una ENUM_TIMEFRAMES del abanico fijo a su bit correspondiente|
//+------------------------------------------------------------------+
int TimeframeToBit(ENUM_TIMEFRAMES tf)
  {
   switch(tf)
     {
      case PERIOD_M5:  return SRMTF_BIT_M5;
      case PERIOD_M15: return SRMTF_BIT_M15;
      case PERIOD_M30: return SRMTF_BIT_M30;
      case PERIOD_H1:  return SRMTF_BIT_H1;
      case PERIOD_H4:  return SRMTF_BIT_H4;
      case PERIOD_D1:  return SRMTF_BIT_D1;
      default:         return 0;
     }
  }

//+------------------------------------------------------------------+
//| Nombre corto de una temporalidad, para logs y etiquetas en el   |
//| gráfico (StringSubstr sobre EnumToString sería frágil ante      |
//| cambios de nombre del enum nativo).                              |
//+------------------------------------------------------------------+
string TimeframeShortName(ENUM_TIMEFRAMES tf)
  {
   switch(tf)
     {
      case PERIOD_M5:  return "M5";
      case PERIOD_M15: return "M15";
      case PERIOD_M30: return "M30";
      case PERIOD_H1:  return "H1";
      case PERIOD_H4:  return "H4";
      case PERIOD_D1:  return "D1";
      case PERIOD_W1:  return "W1";
      case PERIOD_MN1: return "MN1";
      default:         return EnumToString(tf);
     }
  }

//+------------------------------------------------------------------+
//| Arma la etiqueta de confluencia ("M15+H1+H4") a partir del mask |
//+------------------------------------------------------------------+
string TfMaskToLabel(int mask)
  {
   string label = "";
   if((mask & SRMTF_BIT_M5)  != 0) label += (label == "" ? "" : "+") + "M5";
   if((mask & SRMTF_BIT_M15) != 0) label += (label == "" ? "" : "+") + "M15";
   if((mask & SRMTF_BIT_M30) != 0) label += (label == "" ? "" : "+") + "M30";
   if((mask & SRMTF_BIT_H1)  != 0) label += (label == "" ? "" : "+") + "H1";
   if((mask & SRMTF_BIT_H4)  != 0) label += (label == "" ? "" : "+") + "H4";
   if((mask & SRMTF_BIT_D1)  != 0) label += (label == "" ? "" : "+") + "D1";
   return label;
  }
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - Inputs del EA
//==================================================================+

input group "General"
input long   InpMagicNumber       = 555113;          // Magic number
input int    InpSlippage          = 10;              // Slippage en puntos
input ENUM_TIMEFRAMES InpBaseTimeframe = PERIOD_CURRENT; // Temporalidad base (PERIOD_CURRENT = la del gráfico)
input bool   InpVerboseLog        = true;            // Log detallado de niveles seleccionados en cada recálculo
input double InpMinEntryDistanceAtr = 1.0;           // Distancia mínima entre una entrada nueva y una posición propia de su misma clase (x ATR base; se omite si la distancia es <= a este valor; 0 = sin mínimo)
input double InpMaxSpreadAtr      = 0.0;             // Spread máximo permitido para abrir (x ATR base; 0 = sin filtro)

input group "Detección de Niveles"
input int    InpBarsToAnalyze     = 500;             // N velas a analizar por temporalidad
input int    InpMinTouches        = 3;               // Mínimo de toques (velas distintas) para que una zona sea válida

input group "Clustering (KDE)"
input double InpKdeBandwidthAtr   = 0.5;             // Ancho de banda del kernel (x ATR de esa TF)
input int    InpKdeGridNodes      = 400;             // Nodos mínimos de la grilla de densidad (se amplía si el paso supera 1/4 del ancho de banda)
input double InpMinDensityRatio   = 0.25;            // Densidad mínima relativa al pico, para aceptar un máximo local
input double InpZoneWidthAtr      = 0.5;             // Ancho de pertenencia a la zona (x ATR de esa TF)

input group "Puntaje"
input double InpRelevanceRangeAtr = 20.0;            // D_max: rango de relevancia por distancia al precio (x ATR de esa TF)
input double InpMinWeight         = 0.05;            // Piso del peso lineal por distancia (wj)
input double InpDistPenaltyLambda = 0.15;            // λ: penalización del puntaje por distancia del nivel al precio (x ATR base)
input double InpTouchExponent     = 1.0;             // β: exponente del divisor por toques efectivos (N_eff^β)
input double InpMinSigmaAtr       = 0.02;            // Piso de sigma normalizada (evita colapso a score≈0)
input double InpTimeDecayHalfLife = 200.0;           // Vida media del peso por antigüedad, en velas de cada TF (0 = sin decaimiento)

input group "Multi-Temporalidad"
input double InpTfExponent        = 0.5;             // γ: exponente del divisor por ratio de temporalidad
input double InpMergeToleranceAtr = 0.5;             // Tolerancia de fusión entre niveles cercanos (x ATR base)
input double InpConfluenceBonus   = 0.25;            // Bonus de puntaje por cada TF adicional en confluencia

input group "Selección de Líneas"
input int    InpMaxLinesAbove     = 5;               // Máximo de líneas de venta (resistencias) sobre el precio
input int    InpMaxLinesBelow     = 5;               // Máximo de líneas de compra (soportes) bajo el precio
input double InpMinSeparationAtr  = 1.0;             // Separación mínima entre líneas del mismo lado (x ATR base)

input group "Señal de Entrada"
input ENUM_ENTRY_MODE InpEntryMode = ENTRY_CONFIRMED; // Con confirmación (al cierre de vela) o sin confirmación (al tick)
input double InpTouchToleranceAtr = 0.1;             // Tolerancia mínima de toque del nivel (x ATR base; se afina por sigma de cada nivel)
input double InpMaxLevelScore     = 0.0;             // Puntaje máximo operable: se omiten los niveles con puntaje >= a este valor (menor = mejor nivel; 0 = sin filtro)

input group "Filtro de Volumen (solo con confirmación)"
input int    InpVolumePeriod      = 20;              // Velas previas a la vela señal para el promedio simple de volumen
input bool   InpUseRealVolume     = true;            // Usar volumen real si el símbolo lo provee (fallback a tick volume)

input group "ATR"
input int    InpAtrPeriod         = 14;              // Período ATR (usado en todas las temporalidades)

input group "Control de Exposición (Cobertura)"
input int    InpMaxImbalance      = 5;               // Diferencia máxima permitida entre compras y ventas abiertas (>= 1)

input group "Trailing Stop (único mecanismo de cierre)"
input double InpTrailingTriggerAtrMultiplier = 2.0;  // Inicio del trailing = ATR x este múltiplo (debe ser >= a la distancia)
input double InpTrailingAtrMultiplier     = 2.0;     // Distancia mantenida = ATR x este múltiplo
input double InpTrailingStepAtrMultiplier = 0.1;     // Paso mínimo para volver a mover el SL = ATR x este múltiplo

input group "Ciclo"
input double InpTargetProfitPercent = 10.0;          // Beneficio objetivo del ciclo (% del capital base del ciclo); al alcanzarlo se cierra todo y empieza otro ciclo

input group "Lotaje"
input ENUM_LOT_MODE InpLotMode    = LOT_MODE_FIXED;           // Modo de cálculo del lotaje
input double InpFixedLots         = 0.10;                     // Lotaje fijo (modo LOT_MODE_FIXED)
input double InpCapitalPerMinLot  = 1000.0;                   // Capital base por cada lote mínimo del símbolo (modo LOT_MODE_DYNAMIC): lote = capital / este valor x lote mínimo

input group "Optimización"
input int    InpTesterMinTrades   = 30;                       // Operaciones mínimas para que OnTester puntúe una pasada (menos = 0)

input group "Visualización"
input bool   InpDrawLevels        = true;                     // Dibujar las líneas de niveles seleccionadas
input color  InpColorSupport      = clrLimeGreen;             // Color de las líneas de soporte (compra)
input color  InpColorResistance   = clrTomato;                // Color de las líneas de resistencia (venta)

//==================================================================+
//| SECCION - Utilidades de simbolo (tick, stops level, filling, posicion propia)
//==================================================================+

//+------------------------------------------------------------------+
//|                                                   SymbolUtils.mqh |
//|  Utilidades de símbolo/cuenta compartidas: normalización de       |
//|  precios al tick del instrumento, distancia mínima de stops del  |
//|  bróker, modo de llenado soportado y selección de la posición    |
//|  propia (symbol + magic).                                         |
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| Redondea un precio al múltiplo de SYMBOL_TRADE_TICK_SIZE más      |
//| cercano. CTrade NO normaliza: enviar un SL/TP derivado de ATR sin |
//| redondear provoca TRADE_RETCODE_INVALID_STOPS (10016) en          |
//| instrumentos cuyo tick no es potencia de 10 (índices, futuros).   |
//+------------------------------------------------------------------+
double NormalizePriceToTick(double price)
  {
   int    digits   = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);

   if(tickSize <= 0.0)
      return NormalizeDouble(price, digits);

   return NormalizeDouble(MathRound(price / tickSize) * tickSize, digits);
  }

//+------------------------------------------------------------------+
//| Distancia de congelamiento (en precio): si el SL/TP VIGENTE de una|
//| posición está a menos de esto del precio, el servidor rechaza    |
//| cualquier modificación (retcode 10029).                          |
//+------------------------------------------------------------------+
double GetFreezeDistance(void)
  {
   long   freezeLevelPoints = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
   double point             = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   return (double)freezeLevelPoints * point;
  }

//+------------------------------------------------------------------+
//| Distancia mínima (en precio) que el bróker exige entre el precio |
//| de mercado y un SL/TP nuevo. Se toma el mayor entre stops level y |
//| freeze level: un stop nuevo dentro de la zona congelada tampoco   |
//| podría modificarse después. 0 = sin restricción declarada.        |
//+------------------------------------------------------------------+
double GetMinStopDistance(void)
  {
   long   stopsLevelPoints = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double point            = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   return MathMax((double)stopsLevelPoints * point, GetFreezeDistance());
  }

//+------------------------------------------------------------------+
//| Precio contra el que el servidor valida SL/TP: Bid para compras,  |
//| Ask para ventas (el lado al que se CIERRA la posición, no el lado |
//| al que se abre).                                                  |
//+------------------------------------------------------------------+
double GetStopReferencePrice(bool isBuy)
  {
   return isBuy ? SymbolInfoDouble(_Symbol, SYMBOL_BID) : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
  }

//+------------------------------------------------------------------+
//| Verifica que un SL/TP respete la distancia mínima del bróker.     |
//| 'isBuy' = tipo de posición; 'isStopLoss' define de qué lado del   |
//| precio de referencia debe quedar el nivel. 'refPrice' debe venir  |
//| de GetStopReferencePrice().                                       |
//+------------------------------------------------------------------+
bool IsStopDistanceValid(bool isBuy, bool isStopLoss, double refPrice, double stopPrice)
  {
   if(stopPrice <= 0.0)
      return true; // sin stop definido: nada que validar

   double minDistance = GetMinStopDistance();
   if(minDistance <= 0.0)
      return true;

   //--- SL de compra y TP de venta van por debajo del precio; los otros dos por encima
   bool mustBeBelow = (isBuy == isStopLoss);

   if(mustBeBelow)
      return (refPrice - stopPrice) >= minDistance;

   return (stopPrice - refPrice) >= minDistance;
  }

//+------------------------------------------------------------------+
//| Modo de llenado realmente soportado por el símbolo. Fijar         |
//| ORDER_FILLING_FOK a ciegas hace que todas las órdenes se rechacen |
//| con retcode 10030 en instrumentos que solo admiten IOC o Return.  |
//+------------------------------------------------------------------+
ENUM_ORDER_TYPE_FILLING SelectFillingMode(void)
  {
   long filling = SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);

   if((filling & SYMBOL_FILLING_FOK) != 0)
      return ORDER_FILLING_FOK;
   if((filling & SYMBOL_FILLING_IOC) != 0)
      return ORDER_FILLING_IOC;

   return ORDER_FILLING_RETURN;
  }

//+------------------------------------------------------------------+
//| Selecciona la posición de índice 'index' y devuelve su ticket     |
//| solo si es propia (símbolo actual + magic); 0 en otro caso.       |
//| PositionSelect(_Symbol) no sirve en cuentas de cobertura: puede   |
//| seleccionar la posición de otro EA o una manual. Punto único de   |
//| filtrado para todo recorrido de posiciones propias del EA.        |
//+------------------------------------------------------------------+
ulong SelectOwnPosition(int index, long magicNumber)
  {
   ulong ticket = PositionGetTicket(index); // selecciona la posición al obtener el ticket
   if(ticket == 0)
      return 0;
   if(PositionGetString(POSITION_SYMBOL) != _Symbol)
      return 0;
   if(PositionGetInteger(POSITION_MAGIC) != magicNumber)
      return 0;
   return ticket;
  }

//+------------------------------------------------------------------+
//| Cuenta las posiciones propias (símbolo actual + magic) abiertas,  |
//| separadas por clase: compras y ventas.                            |
//+------------------------------------------------------------------+
void CountOwnPositionsByType(long magicNumber, int &buysOut, int &sellsOut)
  {
   buysOut  = 0;
   sellsOut = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      if(SelectOwnPosition(i, magicNumber) == 0)
         continue;
      if(PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY)
         buysOut++;
      else
         sellsOut++;
     }
  }

//+------------------------------------------------------------------+
//| Trading automático habilitado en terminal, programa y cuenta.     |
//| Sin esto, cada tick generaría un envío o PositionModify fallido.  |
//+------------------------------------------------------------------+
bool IsAutoTradingAllowed(void)
  {
   return TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) != 0
          && MQLInfoInteger(MQL_TRADE_ALLOWED) != 0
          && AccountInfoInteger(ACCOUNT_TRADE_EXPERT) != 0
          && AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) != 0;
  }

//+------------------------------------------------------------------+
//| El símbolo admite abrir una posición nueva en esa dirección       |
//| (mercado cerrado, solo-cierre, solo-largos o solo-cortos).        |
//+------------------------------------------------------------------+
bool IsSymbolOpenAllowed(bool isBuy)
  {
   ENUM_SYMBOL_TRADE_MODE mode = (ENUM_SYMBOL_TRADE_MODE)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_MODE);
   switch(mode)
     {
      case SYMBOL_TRADE_MODE_FULL:      return true;
      case SYMBOL_TRADE_MODE_LONGONLY:  return isBuy;
      case SYMBOL_TRADE_MODE_SHORTONLY: return !isBuy;
      default:                          return false; // DISABLED o CLOSEONLY
     }
  }
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CBarMonitor: deteccion de vela nueva
//==================================================================+

//+------------------------------------------------------------------+
//|                                                  BarMonitor.mqh |
//|  CBarMonitor: detecta el cierre de una vela nueva en una TF dada|
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//| CBarMonitor: instanciable una vez por temporalidad a monitorear.|
//| Usada tanto para la TF base (gate de señal) como para cada TF   |
//| del abanico (gate de recálculo de zonas, ver LevelRepository).  |
//+------------------------------------------------------------------+
class CBarMonitor
  {
private:
   ENUM_TIMEFRAMES   m_timeframe;
   datetime          m_lastBarTime;

public:
                     CBarMonitor(void) : m_timeframe(PERIOD_CURRENT), m_lastBarTime(0) {}

   void              Init(ENUM_TIMEFRAMES timeframe)
     {
      m_timeframe   = timeframe;
      m_lastBarTime = 0;
     }

   //--- true una única vez por vela nueva cerrada de m_timeframe
   bool              IsNewBar(void)
     {
      datetime currentBarTime = iTime(_Symbol, m_timeframe, 0);
      if(currentBarTime == 0)
         return false; // historial aún no disponible para esta TF

      if(currentBarTime == m_lastBarTime)
         return false;

      m_lastBarTime = currentBarTime;
      return true;
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CAtrProvider: handles de ATR por temporalidad
//==================================================================+

//+------------------------------------------------------------------+
//|                                                 AtrProvider.mqh |
//|  CAtrProvider: un handle de ATR por temporalidad, creado una    |
//|  sola vez en OnInit y liberado en OnDeinit (regla del estándar).|
//+------------------------------------------------------------------+

//--- Peor caso: 7 temporalidades del repositorio (abanico + base fuera del abanico).
//--- Se deja margen.
#define SRMTF_MAX_ATR_HANDLES 10

//+------------------------------------------------------------------+
//| CAtrProvider: registra handles de iATR bajo demanda (Register), |
//| todos creados antes de operar, y expone el valor por TF+shift.  |
//+------------------------------------------------------------------+
class CAtrProvider
  {
private:
   ENUM_TIMEFRAMES   m_timeframes[SRMTF_MAX_ATR_HANDLES];
   int               m_handles[SRMTF_MAX_ATR_HANDLES];
   int               m_count;
   int               m_period;

   int               FindSlot(ENUM_TIMEFRAMES tf)
     {
      for(int i = 0; i < m_count; i++)
         if(m_timeframes[i] == tf)
            return i;
      return -1;
     }

public:
                     CAtrProvider(void) : m_count(0), m_period(14) {}

   void              SetPeriod(int period) { m_period = period; }

   //--- Crea (si no existe) el handle de ATR para 'tf'. Llamar solo desde OnInit.
   bool              Register(ENUM_TIMEFRAMES tf)
     {
      if(FindSlot(tf) >= 0)
         return true;

      if(m_count >= SRMTF_MAX_ATR_HANDLES)
        {
         Print(__FUNCTION__, ": excedido el máximo de handles ATR (", SRMTF_MAX_ATR_HANDLES, ")");
         return false;
        }

      int handle = iATR(_Symbol, tf, m_period);
      if(handle == INVALID_HANDLE)
        {
         Print(__FUNCTION__, ": no se pudo crear el handle de ATR para ", EnumToString(tf),
               ", code=", GetLastError());
         return false;
        }

      m_timeframes[m_count] = tf;
      m_handles[m_count]    = handle;
      m_count++;
      return true;
     }

   void              Deinit(void)
     {
      for(int i = 0; i < m_count; i++)
         if(m_handles[i] != INVALID_HANDLE)
            IndicatorRelease(m_handles[i]);
      m_count = 0;
     }

   //--- Valor de ATR en la vela shift (0 = vela en formación, 1 = última cerrada)
   bool              GetValue(ENUM_TIMEFRAMES tf, int shift, double &out)
     {
      int slot = FindSlot(tf);
      if(slot < 0)
        {
         Print(__FUNCTION__, ": TF ", EnumToString(tf), " no registrada");
         return false;
        }

      double buffer[];
      ArraySetAsSeries(buffer, true);

      if(CopyBuffer(m_handles[slot], 0, shift, 1, buffer) <= 0)
        {
         Print(__FUNCTION__, ": error copiando ATR de ", EnumToString(tf), ", code=", GetLastError());
         return false;
        }

      out = buffer[0];
      return (out > 0.0);
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CPointCollector (paso 1): maximos y minimos
//==================================================================+

//+------------------------------------------------------------------+
//|                                              PointCollector.mqh |
//|  CPointCollector: paso 1 — extrae los 2N máximos y mínimos de   |
//|  las últimas N velas cerradas de una temporalidad.               |
//+------------------------------------------------------------------+


//+------------------------------------------------------------------+
//| CPointCollector: sin estado entre llamadas; LevelRepository es  |
//| quien decide cuándo volver a invocarla (gate por vela nueva de  |
//| cada TF, ver §4 del plan).                                       |
//+------------------------------------------------------------------+
class CPointCollector
  {
private:
   int               m_barsToAnalyze;

public:
                     CPointCollector(void) : m_barsToAnalyze(300) {}

   void              SetBarsToAnalyze(int n) { m_barsToAnalyze = n; }

   //--- true si hay suficiente historial descargado en 'tf' para analizar N velas
   bool              IsReady(ENUM_TIMEFRAMES tf)
     {
      return Bars(_Symbol, tf) >= (m_barsToAnalyze + 2);
     }

   //--- Llena 'points' con los 2N puntos (High/Low) de las N velas cerradas [1..N] de 'tf'.
   //--- Devuelve false si el historial no está disponible (llamar antes IsReady()).
   bool              Collect(ENUM_TIMEFRAMES tf, SPricePoint &points[])
     {
      if(!IsReady(tf))
         return false;

      MqlRates rates[];
      ArraySetAsSeries(rates, true);

      int copied = CopyRates(_Symbol, tf, 1, m_barsToAnalyze, rates);
      if(copied <= 0)
        {
         Print(__FUNCTION__, ": error copiando rates de ", EnumToString(tf), ", code=", GetLastError());
         return false;
        }

      ArrayResize(points, copied * 2);

      for(int i = 0; i < copied; i++)
        {
         int highIdx = i * 2;
         int lowIdx  = i * 2 + 1;

         points[highIdx].price    = rates[i].high;
         points[highIdx].barShift = i + 1; // shift real respecto a la vela en formación
         points[highIdx].isHigh   = true;
         points[highIdx].weight   = 1.0;   // se recalcula en LevelFitter (paso 4)

         points[lowIdx].price    = rates[i].low;
         points[lowIdx].barShift = i + 1;
         points[lowIdx].isHigh   = false;
         points[lowIdx].weight   = 1.0;
        }

      return true;
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CZoneFinder (paso 2): clustering por KDE
//==================================================================+

//+------------------------------------------------------------------+
//|                                                   ZoneFinder.mqh |
//|  CZoneFinder: paso 2 — detecta zonas de concentración de puntos |
//|  mediante estimación de densidad por kernel (KDE, Epanechnikov).|
//+------------------------------------------------------------------+


//--- Techo de nodos de la grilla KDE: acota el costo por TF cuando el rango de precio
//--- es muy amplio respecto del ancho de banda (p.ej. D1 con ATR bajo).
#define SRMTF_KDE_MAX_NODES 20000

//+------------------------------------------------------------------+
//| CZoneFinder: sin estado entre llamadas. Toda la configuración se|
//| pasa por parámetro para que LevelRepository controle los inputs.|
//+------------------------------------------------------------------+
class CZoneFinder
  {
private:
   //--- Kernel de Epanechnikov: K(u) = 0.75(1-u^2) para |u|<=1, 0 fuera. Soporte compacto.
   double            Kernel(double u)
     {
      if(u <= -1.0 || u >= 1.0)
         return 0.0;
      return 0.75 * (1.0 - u * u);
     }

   //--- Ordena los índices de 'points' por precio ascendente (insertion sort;
   //--- M típicamente < 1000, suficiente y sin dependencias externas).
   void              SortIndicesByPrice(const SPricePoint &points[], int &order[])
     {
      int n = ArraySize(points);
      ArrayResize(order, n);
      for(int i = 0; i < n; i++)
         order[i] = i;

      for(int i = 1; i < n; i++)
        {
         int   key   = order[i];
         double keyP = points[key].price;
         int j = i - 1;
         while(j >= 0 && points[order[j]].price > keyP)
           {
            order[j + 1] = order[j];
            j--;
           }
         order[j + 1] = key;
        }
     }

public:
   //--- Detecta zonas de concentración en 'points' (todas de la misma TF).
   //--- 'atrRef' = ATR de esa TF. Los parámetros vienen de los inputs "Clustering (KDE)".
   //--- Devuelve las zonas encontradas en 'zonesOut' (sin ajustar todavía: solo membresía).
   bool              FindZones(const SPricePoint &points[],
                                ENUM_TIMEFRAMES timeframe,
                                double atrRef,
                                double bandwidthAtrMul,
                                double zoneWidthAtrMul,
                                double minDensityRatio,
                                int    gridNodesMin,
                                int    minTouches,
                                SLevelZone &zonesOut[])
     {
      int m = ArraySize(points);
      ArrayResize(zonesOut, 0);

      if(m == 0 || atrRef <= 0.0)
         return false;

      double h = bandwidthAtrMul * atrRef;
      if(h <= 0.0)
         return false;

      //--- Orden ascendente por precio: permite ventana deslizante O(G+M) en vez de O(G*M)
      int order[];
      SortIndicesByPrice(points, order);

      double priceMin = points[order[0]].price;
      double priceMax = points[order[m - 1]].price;
      if(priceMax <= priceMin)
         return false; // todos los puntos al mismo precio: no hay dispersión que analizar

      //--- El paso de la grilla debe ser <= h/4: con soporte compacto (Epanechnikov), un
      //--- paso mayor que el ancho de banda deja picos de densidad entre nodos sin
      //--- evaluar, y en TFs altas (rango de precio amplio) se perdían zonas enteras.
      //--- 'gridNodesMin' es solo el piso; se amplía lo necesario, sin bajar del tick
      //--- del símbolo (no hay resolución real por debajo) y con un techo de cómputo.
      double range      = priceMax - priceMin;
      int    nodesByBw  = (int)MathCeil(range / (h / 4.0)) + 1;
      double tickSize   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      int    maxByTick  = (tickSize > 0.0) ? (int)MathFloor(range / tickSize) + 1 : SRMTF_KDE_MAX_NODES;
      int    gridNodes  = MathMax(gridNodesMin, nodesByBw);
      gridNodes = MathMin(gridNodes, MathMin(maxByTick, SRMTF_KDE_MAX_NODES));
      gridNodes = MathMax(2, gridNodes);

      double step = (priceMax - priceMin) / (gridNodes - 1);

      double density[];
      ArrayResize(density, gridNodes);

      //--- Ventana deslizante [lo, hi) de puntos con precio en [x-h, x+h]
      int lo = 0, hi = 0;
      double maxDensity = 0.0;

      for(int g = 0; g < gridNodes; g++)
        {
         double x = priceMin + g * step;

         while(lo < m && points[order[lo]].price < x - h)
            lo++;
         while(hi < m && points[order[hi]].price <= x + h)
            hi++;

         double f = 0.0;
         for(int k = lo; k < hi; k++)
            f += Kernel((x - points[order[k]].price) / h);

         density[g] = f;
         if(f > maxDensity)
            maxDensity = f;
        }

      if(maxDensity <= 0.0)
         return false;

      double densityFloor = minDensityRatio * maxDensity;

      //--- Máximos locales de la densidad por sobre el piso relativo
      double centers[];
      int    centerCount = 0;
      ArrayResize(centers, gridNodes);

      for(int g = 1; g < gridNodes - 1; g++)
        {
         if(density[g] >= densityFloor && density[g] >= density[g - 1] && density[g] >= density[g + 1])
           {
            //--- evita registrar mesetas planas como múltiples máximos contiguos. Con la
            //--- grilla fina (paso <= h/4) una meseta abarca varios nodos, así que el umbral
            //--- se mide en ancho de banda y no en pasos de grilla.
            if(centerCount > 0 && MathAbs(centers[centerCount - 1] - (priceMin + g * step)) < MathMax(step * 2.0, h * 0.5))
               continue;
            centers[centerCount] = priceMin + g * step;
            centerCount++;
           }
        }

      if(centerCount == 0)
         return false;

      //--- Pertenencia dura: cada punto se asigna al centro más cercano dentro de zoneWidth
      double zoneWidth = zoneWidthAtrMul * atrRef;

      ArrayResize(zonesOut, centerCount);
      for(int z = 0; z < centerCount; z++)
        {
         zonesOut[z].timeframe = timeframe;
         zonesOut[z].center    = centers[z];
         zonesOut[z].atrRef    = atrRef;
         ArrayResize(zonesOut[z].pointIdx, 0);
        }

      for(int j = 0; j < m; j++)
        {
         double bestDist = -1.0;
         int    bestZone = -1;

         for(int z = 0; z < centerCount; z++)
           {
            double d = MathAbs(points[j].price - centers[z]);
            if(d > zoneWidth)
               continue;
            if(bestZone < 0 || d < bestDist)
              {
               bestDist = d;
               bestZone = z;
              }
           }

         if(bestZone >= 0)
           {
            int n = ArraySize(zonesOut[bestZone].pointIdx);
            ArrayResize(zonesOut[bestZone].pointIdx, n + 1, m);
            zonesOut[bestZone].pointIdx[n] = j;
           }
        }

      //--- Descarta zonas con menos toques que el mínimo exigido.
      //---
      //--- Un "toque" es una VELA distinta, no un punto: como cada vela aporta su máximo
      //--- y su mínimo, contar puntos permitiría que una sola vela ancha (con ambos
      //--- extremos dentro de la zona) valiera por dos, y una zona de 2 velas pasaría el
      //--- mínimo de 3. El ajuste WLS y N_eff siguen usando TODOS los puntos: esto solo
      //--- cambia el criterio de descarte.
      //---
      //--- Se cuenta con un array de sellos indexado por barShift (en vez de comparar
      //--- todos contra todos): O(puntos) en total y sin asumir ningún orden previo.
      int maxBarShift = 0;
      for(int j = 0; j < m; j++)
         if(points[j].barShift > maxBarShift)
            maxBarShift = points[j].barShift;

      int barStamp[];
      ArrayResize(barStamp, maxBarShift + 1);
      ArrayInitialize(barStamp, -1);

      SLevelZone kept[];
      int keptCount = 0;
      ArrayResize(kept, centerCount);
      for(int z = 0; z < centerCount; z++)
        {
         int distinctBars = 0;
         int pointCount   = ArraySize(zonesOut[z].pointIdx);

         for(int i = 0; i < pointCount; i++)
           {
            int shift = points[zonesOut[z].pointIdx[i]].barShift;
            if(barStamp[shift] == z)
               continue; // esta vela ya se contó para esta zona
            barStamp[shift] = z;
            distinctBars++;
           }

         zonesOut[z].distinctBars = distinctBars; // se conserva para mostrarlo al usuario más adelante

         if(distinctBars >= minTouches)
           {
            kept[keptCount] = zonesOut[z];
            keptCount++;
           }
        }

      ArrayResize(zonesOut, keptCount);
      for(int z = 0; z < keptCount; z++)
         zonesOut[z] = kept[z];

      return (keptCount > 0);
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CLevelFitter (pasos 3-4): minimos cuadrados ponderados + puntaje
//==================================================================+

//+------------------------------------------------------------------+
//|                                                  LevelFitter.mqh |
//|  CLevelFitter: pasos 3-4 — ajusta cada zona por mínimos          |
//|  cuadrados ponderados y calcula su puntaje (ver PLAN.md §3.3-3.5)|
//+------------------------------------------------------------------+


//+------------------------------------------------------------------+
//| CLevelFitter: sin estado entre llamadas. Recibe todos los       |
//| parámetros de puntaje explícitos para que LevelRepository        |
//| controle los inputs "Puntaje".                                   |
//+------------------------------------------------------------------+
class CLevelFitter
  {
public:
   //--- Ajusta una zona: calcula L* (WLS), sigma, N_eff y el puntaje bruto (sin
   //--- escalar por temporalidad — eso lo hace LevelRepository en el paso 5).
   //--- 'atrT'    = ATR de la temporalidad de la zona (usado en pesos y sigma normalizada).
   //--- 'atrBase' = ATR de la temporalidad base (usado en la penalización por distancia,
   //--- para que todos los niveles compitan con la misma vara de "distancia relevante hoy").
   bool              FitZone(const SPricePoint &points[],
                              const SLevelZone &zone,
                              double currentPrice,
                              double atrT,
                              double atrBase,
                              double relevanceRangeAtrMul,
                              double minWeight,
                              double distPenaltyLambda,
                              double touchExponent,
                              double minSigmaAtr,
                              double timeDecayHalfLife,
                              SLevel &levelOut)
     {
      int n = ArraySize(zone.pointIdx);
      if(n == 0 || atrT <= 0.0 || atrBase <= 0.0)
         return false;

      double dMax = relevanceRangeAtrMul * atrT;
      if(dMax <= 0.0)
         return false;

      //--- Dos pesos por punto, con roles separados:
      //---  - wTime (antigüedad): define DÓNDE está el nivel. Los toques recientes
      //---    describen mejor la estructura vigente; no sesga hacia ningún precio.
      //---  - wDist (distancia al precio actual, paso 4a): solo entra en el PUNTAJE vía
      //---    N_eff. Usarlo en la media desplazaba sistemáticamente L* hacia el precio
      //---    actual, porque los puntos del lado cercano de la zona pesaban más.
      double timeWeights[];
      ArrayResize(timeWeights, n);
      double sumTimeW = 0.0;
      double nEff     = 0.0;

      for(int i = 0; i < n; i++)
        {
         int    idx   = zone.pointIdx[i];
         double wTime = (timeDecayHalfLife > 0.0) ? MathPow(0.5, points[idx].barShift / timeDecayHalfLife) : 1.0;

         double d     = MathAbs(points[idx].price - currentPrice);
         double wDist = MathMax(1.0 - d / dMax, minWeight);

         timeWeights[i] = wTime;
         sumTimeW      += wTime;
         nEff          += wTime * wDist;
        }

      if(sumTimeW <= 0.0 || nEff <= 0.0)
         return false;

      //--- Paso 3: L* = media ponderada por antigüedad (solución cerrada del mínimo cuadrático)
      double sumWP = 0.0;
      for(int i = 0; i < n; i++)
         sumWP += timeWeights[i] * points[zone.pointIdx[i]].price;
      double lStar = sumWP / sumTimeW;

      //--- Dispersión residual ponderada, normalizada por ATR de la TF de la zona
      double sumWResidual = 0.0;
      for(int i = 0; i < n; i++)
        {
         double diff = points[zone.pointIdx[i]].price - lStar;
         sumWResidual += timeWeights[i] * diff * diff;
        }
      double sigma    = MathSqrt(sumWResidual / sumTimeW);
      double sigmaAtr = sigma / atrT;

      //--- Paso 4b: penalización por distancia del nivel al precio actual (en ATR base)
      double distInAtrBase = MathAbs(lStar - currentPrice) / atrBase;
      double penalty       = 1.0 + distPenaltyLambda * distInAtrBase;

      double sigmaAtrFloored = MathMax(sigmaAtr, minSigmaAtr);
      double touchDivisor    = MathPow(nEff, touchExponent);
      if(touchDivisor <= 0.0)
         touchDivisor = 1.0;

      double scoreRaw = (sigmaAtrFloored / touchDivisor) * penalty;

      levelOut.price        = lStar;
      levelOut.sigma        = sigma;
      levelOut.sigmaAtr     = sigmaAtr;
      levelOut.effTouches   = nEff;
      levelOut.touchCandles = zone.distinctBars;
      levelOut.scoreRaw     = scoreRaw;
      levelOut.score        = scoreRaw; // LevelRepository aplica el factor de TF (paso 5)
      levelOut.timeframe    = zone.timeframe;
      levelOut.tfMask       = TimeframeToBit(zone.timeframe);
      levelOut.confluence   = 1;
      levelOut.isResistance = (lStar > currentPrice);

      return true;
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CLevelRepository (pasos 5-6): multi-TF, cache, fusion, seleccion
//==================================================================+

//+------------------------------------------------------------------+
//|                                              LevelRepository.mqh |
//|  CLevelRepository: pasos 5-6 — recorre el abanico M5..D1, cachea|
//|  puntos/zonas por temporalidad, escala puntajes, fusiona por    |
//|  confluencia y selecciona los mejores niveles (ver PLAN.md §3.6-|
//|  §3.7 y §4).                                                      |
//+------------------------------------------------------------------+


//--- 6 temporalidades del abanico fijo (M5..D1) + 1 slot para una TF base que no
//--- pertenezca al abanico (M1, M2, H2, H3...). Sin ese slot extra, un gráfico M1
//--- con todo el abanico habilitado desborda los arrays de tamaño fijo.
#define SRMTF_MAX_TF 7

//--- Caché por temporalidad: puntos y zonas del último recálculo de esa TF
struct STfCache
  {
   ENUM_TIMEFRAMES  tf;
   bool             ready;      // true si hubo historial suficiente para analizarla
   SPricePoint      points[];
   SLevelZone       zones[];
  };

//+------------------------------------------------------------------+
//| CLevelRepository                                                  |
//+------------------------------------------------------------------+
class CLevelRepository
  {
private:
   CPointCollector   m_collector;
   CZoneFinder       m_zoneFinder;
   CLevelFitter      m_fitter;

   ENUM_TIMEFRAMES   m_baseTf;
   ENUM_TIMEFRAMES   m_tfs[SRMTF_MAX_TF];
   CBarMonitor       m_tfBarMonitors[SRMTF_MAX_TF];
   STfCache          m_cache[SRMTF_MAX_TF];
   int               m_tfCount;

   //--- Parámetros "Detección de Niveles" / "Clustering (KDE)"
   int               m_minTouches;
   double            m_kdeBandwidthAtrMul;
   int               m_kdeGridNodes;
   double            m_minDensityRatio;
   double            m_zoneWidthAtrMul;

   //--- Parámetros "Puntaje"
   double            m_relevanceRangeAtrMul;
   double            m_minWeight;
   double            m_distPenaltyLambda;
   double            m_touchExponent;
   double            m_minSigmaAtr;
   double            m_timeDecayHalfLife;

   //--- Parámetros "Multi-Temporalidad"
   double            m_tfExponent;
   double            m_mergeToleranceAtrMul;
   double            m_confluenceBonus;

   //--- Parámetros "Selección de Líneas"
   int               m_maxLinesAbove;
   int               m_maxLinesBelow;
   double            m_minSeparationAtrMul;

   //--- Resultado del último recálculo completo
   SLevel            m_resistances[];
   SLevel            m_supports[];

   int               PopCount(int mask)
     {
      int c = 0;
      while(mask != 0)
        {
         c += (mask & 1);
         mask >>= 1;
        }
      return c;
     }

   //--- Copia profunda de un array de SLevelZone: ArrayCopy() no admite structs con
   //--- arrays dinámicos anidados (pointIdx[]); la asignación struct-a-struct sí hace
   //--- deep copy nativo en MQL5, así que se aplica elemento a elemento.
   void              CopyZones(SLevelZone &dst[], const SLevelZone &src[])
     {
      int n = ArraySize(src);
      ArrayResize(dst, n);
      for(int i = 0; i < n; i++)
         dst[i] = src[i];
     }

   //--- Inserción ordenada ascendente por PeriodSeconds, sin duplicados
   void              InsertSorted(ENUM_TIMEFRAMES &list[], int &count, ENUM_TIMEFRAMES tf)
     {
      for(int i = 0; i < count; i++)
         if(list[i] == tf)
            return; // ya presente

      //--- Guarda defensiva: el dimensionamiento de SRMTF_MAX_TF ya contempla el peor
      //--- caso (base fuera del abanico + las 6 TFs), pero un desborde aquí sería un
      //--- error crítico de runtime, no un fallo silencioso.
      if(count >= ArraySize(list))
        {
         Print(__FUNCTION__, ": lista de temporalidades llena (", ArraySize(list),
               "); se ignora ", EnumToString(tf));
         return;
        }

      int pos = count;
      for(int i = 0; i < count; i++)
        {
         if(PeriodSeconds(tf) < PeriodSeconds(list[i]))
           {
            pos = i;
            break;
           }
        }
      for(int i = count; i > pos; i--)
         list[i] = list[i - 1];
      list[pos] = tf;
      count++;
     }

   //--- Fusiona candidatos por confluencia (complete-linkage 1D) y aplica selección final
   void              MergeAndSelect(SLevel &candidates[], int candCount, double currentPrice, double atrBase)
     {
      ArrayResize(m_resistances, 0);
      ArrayResize(m_supports, 0);

      if(candCount == 0)
         return;

      //--- Orden ascendente por precio (insertion sort; candCount es pequeño)
      for(int i = 1; i < candCount; i++)
        {
         SLevel key = candidates[i];
         int j = i - 1;
         while(j >= 0 && candidates[j].price > key.price)
           {
            candidates[j + 1] = candidates[j];
            j--;
           }
         candidates[j + 1] = key;
        }

      double tolerance = m_mergeToleranceAtrMul * atrBase;

      SLevel merged[];
      int    mergedCount = 0;
      ArrayResize(merged, candCount);

      int groupStart = 0;
      while(groupStart < candCount)
        {
         //--- Se acota el ANCHO TOTAL del grupo (último - primero), no la distancia entre
         //--- vecinos: con chain-linkage, niveles separados 0.5 ATR entre sí se encadenaban
         //--- y fundían en un solo nivel candidatos a varios ATR de distancia.
         int groupEnd = groupStart + 1; // exclusivo
         while(groupEnd < candCount && (candidates[groupEnd].price - candidates[groupStart].price) <= tolerance)
            groupEnd++;

         double sumInvScore = 0.0, sumPriceInvScore = 0.0, sumSigmaInvScore = 0.0, minScore = DBL_MAX;
         int    tfMaskUnion = 0;

         for(int i = groupStart; i < groupEnd; i++)
           {
            double s = MathMax(candidates[i].score, 1.0e-12); // evita división por cero
            double w = 1.0 / s;
            sumInvScore      += w;
            sumPriceInvScore += w * candidates[i].price;
            sumSigmaInvScore += w * candidates[i].sigma;
            if(candidates[i].score < minScore)
               minScore = candidates[i].score;
            tfMaskUnion |= candidates[i].tfMask;
           }

         int k = PopCount(tfMaskUnion);
         if(k == 0)
            k = 1; // seguridad: TF fuera del abanico fijo (p.ej. base = M1) no aporta bit

         SLevel lvl;
         lvl.price        = sumPriceInvScore / sumInvScore;
         lvl.score         = minScore / (1.0 + m_confluenceBonus * (k - 1));
         lvl.scoreRaw       = minScore;
         lvl.tfMask         = tfMaskUnion;
         lvl.confluence     = k;
         lvl.timeframe       = candidates[groupStart].timeframe; // referencia informativa
         lvl.isResistance   = (lvl.price > currentPrice);
         lvl.sigma          = sumSigmaInvScore / sumInvScore; // para dibujar la zona L ± sigma
         lvl.sigmaAtr       = 0.0; // ya no comparable entre TFs tras fusionar; no se usa aguas abajo
         lvl.effTouches     = 0.0;
         lvl.touchCandles   = 0;
         for(int i = groupStart; i < groupEnd; i++)
           {
            lvl.effTouches   += candidates[i].effTouches;
            lvl.touchCandles += candidates[i].touchCandles; // suma de velas distintas por cada TF fusionada
           }

         merged[mergedCount] = lvl;
         mergedCount++;

         groupStart = groupEnd;
        }

      //--- Separa por lado del precio
      SLevel resCand[], supCand[];
      int resN = 0, supN = 0;
      ArrayResize(resCand, mergedCount);
      ArrayResize(supCand, mergedCount);

      for(int i = 0; i < mergedCount; i++)
        {
         if(merged[i].isResistance)
           {
            resCand[resN] = merged[i];
            resN++;
           }
         else
           {
            supCand[supN] = merged[i];
            supN++;
           }
        }

      //--- Orden ascendente por score (menor = mejor) dentro de cada lado
      SortByScore(resCand, resN);
      SortByScore(supCand, supN);

      //--- Separación mínima en ATR base: un umbral en precio absoluto solo tiene
      //--- sentido para un instrumento y un régimen de volatilidad concretos.
      double minSeparation = m_minSeparationAtrMul * atrBase;
      SelectWithSeparation(resCand, resN, m_maxLinesAbove, minSeparation, m_resistances);
      SelectWithSeparation(supCand, supN, m_maxLinesBelow, minSeparation, m_supports);
     }

   void              SortByScore(SLevel &arr[], int n)
     {
      for(int i = 1; i < n; i++)
        {
         SLevel key = arr[i];
         int j = i - 1;
         while(j >= 0 && arr[j].score > key.score)
           {
            arr[j + 1] = arr[j];
            j--;
           }
         arr[j + 1] = key;
        }
     }

   //--- Selección greedy: recorre por puntaje ascendente, acepta si respeta separación mínima
   //--- respecto de todo lo ya aceptado, hasta completar 'maxLines'.
   void              SelectWithSeparation(SLevel &sorted[], int n, int maxLines, double minSeparation, SLevel &out[])
     {
      ArrayResize(out, 0);
      int accepted = 0;

      for(int i = 0; i < n && accepted < maxLines; i++)
        {
         bool farEnough = true;
         for(int j = 0; j < accepted; j++)
           {
            if(MathAbs(sorted[i].price - out[j].price) < minSeparation)
              {
               farEnough = false;
               break;
              }
           }
         if(!farEnough)
            continue;

         ArrayResize(out, accepted + 1);
         out[accepted] = sorted[i];
         accepted++;
        }
     }

public:
                     CLevelRepository(void) : m_tfCount(0) {}

   //--- Registra las temporalidades activas (base + abanico M5..D1 estrictamente
   //--- superior a la base, según §3.6 — todo el abanico se analiza siempre), crea sus
   //--- handles de ATR y prepara el caché. Llamar solo desde OnInit.
   bool              Init(ENUM_TIMEFRAMES baseTf,
                           int barsToAnalyze, int minTouches,
                           double kdeBandwidthAtrMul, int kdeGridNodes, double minDensityRatio, double zoneWidthAtrMul,
                           double relevanceRangeAtrMul, double minWeight, double distPenaltyLambda,
                           double touchExponent, double minSigmaAtr, double timeDecayHalfLife,
                           double tfExponent, double mergeToleranceAtrMul, double confluenceBonus,
                           int maxLinesAbove, int maxLinesBelow, double minSeparationAtrMul,
                           CAtrProvider &atr)
     {
      m_baseTf = baseTf;

      m_minTouches           = MathMax(2, minTouches);
      m_kdeBandwidthAtrMul   = kdeBandwidthAtrMul;
      m_kdeGridNodes         = MathMax(10, kdeGridNodes);
      m_minDensityRatio      = minDensityRatio;
      m_zoneWidthAtrMul      = zoneWidthAtrMul;
      m_relevanceRangeAtrMul = relevanceRangeAtrMul;
      m_minWeight            = minWeight;
      m_distPenaltyLambda    = distPenaltyLambda;
      m_touchExponent        = touchExponent;
      m_minSigmaAtr          = minSigmaAtr;
      m_timeDecayHalfLife    = MathMax(0.0, timeDecayHalfLife);
      m_tfExponent           = tfExponent;
      m_mergeToleranceAtrMul = mergeToleranceAtrMul;
      m_confluenceBonus      = confluenceBonus;
      m_maxLinesAbove        = MathMax(0, maxLinesAbove);
      m_maxLinesBelow        = MathMax(0, maxLinesBelow);
      m_minSeparationAtrMul  = MathMax(0.0, minSeparationAtrMul);

      m_collector.SetBarsToAnalyze(barsToAnalyze);

      //--- Construye la lista de TFs activas: base (siempre) + abanico fijo M5..D1
      //--- estrictamente superior a la base (paso 5 del plan, §3.6).
      ENUM_TIMEFRAMES fan[6] = { PERIOD_M5, PERIOD_M15, PERIOD_M30, PERIOD_H1, PERIOD_H4, PERIOD_D1 };

      ENUM_TIMEFRAMES active[SRMTF_MAX_TF];
      int             activeCount = 0;

      InsertSorted(active, activeCount, baseTf); // la base siempre se analiza

      for(int i = 0; i < 6; i++)
        {
         if(PeriodSeconds(fan[i]) <= PeriodSeconds(baseTf))
            continue; // por debajo o igual a la base: ya cubierto o fuera de alcance
         InsertSorted(active, activeCount, fan[i]);
        }

      m_tfCount = activeCount;
      for(int i = 0; i < m_tfCount; i++)
        {
         m_tfs[i] = active[i];
         m_tfBarMonitors[i].Init(active[i]);
         m_cache[i].tf    = active[i];
         m_cache[i].ready = false;

         if(!atr.Register(active[i]))
            return false;
        }

      if(m_tfCount == 0)
        {
         Print(__FUNCTION__, ": no quedó ninguna temporalidad activa en el abanico");
         return false;
        }

      return true;
     }

   //--- true cuando todas las TFs activas tienen historial suficiente ya cacheado.
   //--- El EA no debe operar (ni dibujar) hasta que esto sea true.
   bool              IsFullyReady(void)
     {
      for(int i = 0; i < m_tfCount; i++)
         if(!m_cache[i].ready)
            return false;
      return true;
     }

   //--- Pasos 1-2: recalcula puntos+zonas de cada TF SOLO si le cerró una vela nueva
   //--- (caché por TF, ver §4 del plan). Llamar en cada tick nuevo de la TF base.
   void              RefreshZones(CAtrProvider &atr)
     {
      for(int i = 0; i < m_tfCount; i++)
        {
         bool mustRecompute = m_tfBarMonitors[i].IsNewBar() || !m_cache[i].ready;
         if(!mustRecompute)
            continue;

         //--- IsNewBar() ya consumió el evento de vela nueva de esta TF. Si a partir de
         //--- aquí algo falla, hay que invalidar el caché: dejarlo como 'ready' con las
         //--- zonas de la vela anterior haría operar sobre niveles rancios hasta el
         //--- siguiente cierre de esa TF (hasta 24 h en D1). Con ready=false se reintenta
         //--- en la próxima vela base y, mientras tanto, IsFullyReady() bloquea la operativa.
         m_cache[i].ready = false;

         if(!m_collector.IsReady(m_tfs[i]))
            continue; // historial insuficiente todavía; se reintenta en el próximo tick

         SPricePoint pts[];
         if(!m_collector.Collect(m_tfs[i], pts))
            continue;

         double atrT;
         if(!atr.GetValue(m_tfs[i], 1, atrT))
            continue;

         SLevelZone zones[];
         m_zoneFinder.FindZones(pts, m_tfs[i], atrT,
                                 m_kdeBandwidthAtrMul, m_zoneWidthAtrMul, m_minDensityRatio,
                                 m_kdeGridNodes, m_minTouches, zones);

         //--- ArrayCopy no reduce el destino: sin el resize previo, un refresco que
         //--- devuelva menos velas dejaría puntos rancios en la cola del caché.
         ArrayResize(m_cache[i].points, ArraySize(pts));
         ArrayCopy(m_cache[i].points, pts); // SPricePoint no tiene arrays dinámicos: ArrayCopy es válido
         CopyZones(m_cache[i].zones, zones); // SLevelZone SÍ tiene un array dinámico (pointIdx[]):
                                              // ArrayCopy() lo rechaza (error 216); se copia elemento
                                              // a elemento vía asignación de struct (deep copy nativo)
         m_cache[i].ready = true;
        }
     }

   //--- Pasos 3-6: reajusta (WLS+puntaje), escala por TF, funde por confluencia y
   //--- selecciona los mejores niveles. Llamar en cada vela nueva de la TF base
   //--- (después de RefreshZones), ya que 'currentPrice' cambia cada vela base.
   bool              RecomputeLevels(double currentPrice, CAtrProvider &atr)
     {
      if(!IsFullyReady())
         return false;

      double atrBase;
      if(!atr.GetValue(m_baseTf, 1, atrBase) || atrBase <= 0.0)
         return false;

      SLevel candidates[];
      int    candCount = 0;

      for(int i = 0; i < m_tfCount; i++)
        {
         double atrT;
         if(!atr.GetValue(m_tfs[i], 1, atrT) || atrT <= 0.0)
            continue;

         double ratio    = (double)PeriodSeconds(m_tfs[i]) / (double)PeriodSeconds(m_baseTf);
         double tfFactor = MathPow(ratio, m_tfExponent);
         if(tfFactor <= 0.0)
            tfFactor = 1.0;

         int zoneCount = ArraySize(m_cache[i].zones);
         for(int z = 0; z < zoneCount; z++)
           {
            SLevel lvl;
            if(!m_fitter.FitZone(m_cache[i].points, m_cache[i].zones[z], currentPrice, atrT, atrBase,
                                  m_relevanceRangeAtrMul, m_minWeight, m_distPenaltyLambda,
                                  m_touchExponent, m_minSigmaAtr, m_timeDecayHalfLife, lvl))
               continue;

            lvl.score = lvl.scoreRaw / tfFactor; // paso 5: escala por temporalidad

            ArrayResize(candidates, candCount + 1, 64);
            candidates[candCount] = lvl;
            candCount++;
           }
        }

      MergeAndSelect(candidates, candCount, currentPrice, atrBase);
      return true;
     }

   int               GetResistanceCount(void) { return ArraySize(m_resistances); }
   int               GetSupportCount(void)    { return ArraySize(m_supports); }

   bool              GetResistance(int i, SLevel &out)
     {
      if(i < 0 || i >= ArraySize(m_resistances))
         return false;
      out = m_resistances[i];
      return true;
     }

   bool              GetSupport(int i, SLevel &out)
     {
      if(i < 0 || i >= ArraySize(m_supports))
         return false;
      out = m_supports[i];
      return true;
     }

   //--- Copias completas para el renderer y el log verboso (SLevel no contiene
   //--- arrays dinámicos, así que ArrayCopy es válido elemento a elemento).
   void              GetResistances(SLevel &out[]) { ArrayCopy(out, m_resistances); }
   void              GetSupports(SLevel &out[])    { ArrayCopy(out, m_supports); }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CVolumeFilter: regla 1 (volumen > SMA)
//==================================================================+

//+------------------------------------------------------------------+
//|                                                 VolumeFilter.mqh |
//|  CVolumeFilter: regla 1 del estándar — volumen de la vela        |
//|  recién cerrada > promedio de las N previas (no incluye la vela |
//|  evaluada). Usa volumen real si el símbolo lo provee, con        |
//|  fallback automático a tick volume.                              |
//+------------------------------------------------------------------+

class CVolumeFilter
  {
private:
   ENUM_TIMEFRAMES   m_timeframe;
   int               m_period;
   bool              m_useRealVolumeIfAvailable;

   //--- Copia volumen [shift, shift+count-1] directamente en 'out' (as-series: índice 0
   //--- = vela 'shift'); intenta volumen real primero (si está habilitado) y cae a tick
   //--- volume si no hay datos reales para ese rango. Se copia directo al destino, sin
   //--- ArrayCopy intermedio: copiar entre un array as-series y uno que no lo es deja
   //--- el orden dependiente del flag de indexación, e índice 0 dejaría de ser la vela
   //--- evaluada.
   bool              CopyVolumeRange(int shift, int count, long &out[])
     {
      ArraySetAsSeries(out, true);

      if(m_useRealVolumeIfAvailable)
        {
         int copiedReal = CopyRealVolume(_Symbol, m_timeframe, shift, count, out);
         if(copiedReal == count)
           {
            long sum = 0;
            for(int i = 0; i < copiedReal; i++)
               sum += out[i];
            if(sum > 0) // volumen real disponible y no todo-cero: el símbolo sí lo reporta
               return true;
           }
        }

      int copiedTick = CopyTickVolume(_Symbol, m_timeframe, shift, count, out);
      if(copiedTick != count)
        {
         Print(__FUNCTION__, ": error copiando volumen, code=", GetLastError());
         return false;
        }

      return true;
     }

public:
                     CVolumeFilter(void) : m_timeframe(PERIOD_CURRENT),
                                            m_period(20),
                                            m_useRealVolumeIfAvailable(true) {}

   void              Init(ENUM_TIMEFRAMES timeframe, int period, bool useRealVolumeIfAvailable)
     {
      m_timeframe                = timeframe;
      m_period                   = period;
      m_useRealVolumeIfAvailable = useRealVolumeIfAvailable;
     }

   //--- Regla 1: volumen de la última vela cerrada (shift 1) > promedio de las
   //--- m_period velas previas a esa (shift 2..m_period+1).
   //---
   //--- Se copia TODO el rango en una sola llamada, a propósito. Con dos llamadas
   //--- separadas, el fallback real→tick se decide de forma independiente en cada una:
   //--- si la vela evaluada tuviera volumen real 0 (instrumento ilíquido, borde de
   //--- sesión) pero las previas no, se compararía un volumen de ticks contra un
   //--- promedio de volumen real — dos escalas distintas, comparación sin sentido.
   bool              IsVolumeConfirmed(void)
     {
      int count = m_period + 1;

      long volumes[];
      if(!CopyVolumeRange(1, count, volumes))
         return false;

      long sum = 0;
      for(int i = 1; i < count; i++) // índice 0 = vela evaluada; se excluye del promedio
         sum += volumes[i];

      double avg = (double)sum / (double)m_period;
      return (double)volumes[0] > avg;
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CRsiFilter: RSI(14) integrado (no configurable)
//==================================================================+

//--- Parámetros fijos del filtro: forman parte de la estrategia, no son inputs.
#define NP_RSI_PERIOD      14
#define NP_RSI_OVERBOUGHT  70.0
#define NP_RSI_OVERSOLD    30.0

//+------------------------------------------------------------------+
//| CRsiFilter: RSI(14) de la última vela cerrada de la TF base.      |
//| Con RSI > 70 no se compra; con RSI < 30 no se vende.              |
//+------------------------------------------------------------------+
class CRsiFilter
  {
private:
   int               m_handle;

public:
                     CRsiFilter(void) : m_handle(INVALID_HANDLE) {}

   bool              Init(ENUM_TIMEFRAMES timeframe)
     {
      m_handle = iRSI(_Symbol, timeframe, NP_RSI_PERIOD, PRICE_CLOSE);
      if(m_handle == INVALID_HANDLE)
        {
         Print(__FUNCTION__, ": no se pudo crear el handle de RSI, code=", GetLastError());
         return false;
        }
      return true;
     }

   void              Deinit(void)
     {
      if(m_handle != INVALID_HANDLE)
         IndicatorRelease(m_handle);
     }

   //--- RSI de la última vela cerrada (shift 1), la misma vela señal. false si aún no hay datos.
   bool              GetValue(double &rsiOut)
     {
      double buffer[];
      ArraySetAsSeries(buffer, true);

      if(CopyBuffer(m_handle, 0, 1, 1, buffer) <= 0)
         return false;

      rsiOut = buffer[0];
      return true;
     }

   bool              IsBuyBlocked(double rsi)  { return rsi > NP_RSI_OVERBOUGHT; }
   bool              IsSellBlocked(double rsi) { return rsi < NP_RSI_OVERSOLD; }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CSignalEngine: toque + (cierre direccional + volumen) + RSI
//==================================================================+

//--- Datos de mercado con los que se evalúa el toque. En ENTRY_CONFIRMED son la vela
//--- recién cerrada (shift 1); en ENTRY_TICK, la apertura de la vela en curso y el
//--- Ask/Bid actuales.
struct SSignalSnapshot
  {
   double           open;
   double           high;
   double           low;
   double           close;
   double           ask;
   double           bid;
  };

#define NP_NOTICE_BUY_RSI   0
#define NP_NOTICE_SELL_RSI  1
#define NP_NOTICE_RSI_DATA  2
#define NP_NOTICE_SLOTS     3

//+------------------------------------------------------------------+
//| CSignalEngine: evalúa los niveles seleccionados contra el mercado |
//| según el modo de entrada. Solo se consideran los lados habilitados|
//| por el llamador (límite de diferencia y distancia mínima).        |
//+------------------------------------------------------------------+
class CSignalEngine
  {
private:
   datetime          m_lastNotice[NP_NOTICE_SLOTS];

   //--- En ENTRY_TICK un rechazo por RSI se repetiría en cada tick mientras el precio siga
   //--- dentro de la zona: se avisa una sola vez por vela base y por tipo de aviso.
   void              NoticeOncePerBar(int slot, ENUM_TIMEFRAMES baseTf, const string message)
     {
      datetime barTime = iTime(_Symbol, baseTf, 0);
      if(barTime == m_lastNotice[slot])
         return;
      m_lastNotice[slot] = barTime;
      Print(message);
     }

   //--- Rechazo en resistencia. Con confirmación: la vela viene DESDE ABAJO (open < L), la
   //--- mecha alcanza la línea y cierra por debajo. La condición sobre 'open' no es
   //--- redundante: los niveles se clasifican contra Close[1], el mismo cierre que se
   //--- evalúa aquí, y sin ella la vela que ROMPE una resistencia quedaría reclasificada
   //--- como soporte y su mecha inferior pasaría por rebote.
   //--- Al tick: la vela en curso abrió bajo la línea y el Bid está dentro de la zona.
   bool              TouchesResistance(ENUM_ENTRY_MODE mode, const SLevel &lvl, const SSignalSnapshot &s, double tol)
     {
      if(mode == ENTRY_CONFIRMED)
         return (s.open < lvl.price) && (s.high >= lvl.price - tol) && (s.close < lvl.price);
      return (s.open < lvl.price) && MathAbs(s.bid - lvl.price) <= tol;
     }

   //--- Rebote en soporte. Con confirmación: la vela viene DESDE ARRIBA, perfora la zona con
   //--- la mecha y cierra de vuelta por encima. Al tick: la vela en curso abrió sobre la
   //--- línea y el Ask (precio real de entrada de una compra) está dentro de la zona.
   bool              TouchesSupport(ENUM_ENTRY_MODE mode, const SLevel &lvl, const SSignalSnapshot &s, double tol)
     {
      if(mode == ENTRY_CONFIRMED)
         return (s.open > lvl.price) && (s.low <= lvl.price + tol) && (s.close > lvl.price);
      return (s.open > lvl.price) && MathAbs(s.ask - lvl.price) <= tol;
     }

   //--- Primer nivel del lado pedido que toca el mercado. Los niveles ya vienen ordenados por
   //--- puntaje ascendente (menor = mejor): el primero que toca es el mejor.
   bool              FindTouchedLevel(bool isSupport, CLevelRepository &repo, ENUM_ENTRY_MODE mode,
                                      const SSignalSnapshot &snap, double touchFloor, double maxLevelScore,
                                      SLevel &levelOut)
     {
      int n = isSupport ? repo.GetSupportCount() : repo.GetResistanceCount();
      for(int i = 0; i < n; i++)
        {
         SLevel lvl;
         bool   found = isSupport ? repo.GetSupport(i, lvl) : repo.GetResistance(i, lvl);
         if(!found)
            continue;

         //--- Filtro de puntaje: los niveles con puntaje >= maxLevelScore no se operan
         if(maxLevelScore > 0.0 && lvl.score >= maxLevelScore)
            continue;

         double zoneTol = MathMax(touchFloor, lvl.sigma); // el nivel es una zona, no un punto
         bool   touched = isSupport ? TouchesSupport(mode, lvl, snap, zoneTol)
                                    : TouchesResistance(mode, lvl, snap, zoneTol);
         if(touched)
           {
            levelOut = lvl;
            return true;
           }
        }
      return false;
     }

public:
                     CSignalEngine(void)
     {
      for(int i = 0; i < NP_NOTICE_SLOTS; i++)
         m_lastNotice[i] = 0;
     }

   //--- directionOut: 1 = compra, -1 = venta. Devuelve false si no hay señal.
   bool              Evaluate(CLevelRepository &repo, ENUM_ENTRY_MODE mode, ENUM_TIMEFRAMES baseTf,
                               double touchToleranceAtrMul, double atrBase, double maxLevelScore,
                               bool allowBuy, bool allowSell,
                               CVolumeFilter &volFilter, CRsiFilter &rsiFilter,
                               int &directionOut, double &triggeredLevelOut)
     {
      directionOut      = 0;
      triggeredLevelOut = 0.0;

      if(!allowBuy && !allowSell)
         return false;

      SSignalSnapshot snap;
      ZeroMemory(snap);

      if(mode == ENTRY_CONFIRMED)
        {
         snap.open  = iOpen(_Symbol, baseTf, 1);
         snap.high  = iHigh(_Symbol, baseTf, 1);
         snap.low   = iLow(_Symbol, baseTf, 1);
         snap.close = iClose(_Symbol, baseTf, 1);
         if(snap.open <= 0.0 || snap.high <= 0.0 || snap.low <= 0.0 || snap.close <= 0.0)
            return false;

         //--- Confirmación de volumen: volumen de la vela señal > promedio simple de las
         //--- InpVolumePeriod velas anteriores a ella (la señal no entra en el promedio).
         if(!volFilter.IsVolumeConfirmed())
            return false;
        }
      else
        {
         snap.open = iOpen(_Symbol, baseTf, 0);
         snap.ask  = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
         snap.bid  = SymbolInfoDouble(_Symbol, SYMBOL_BID);
         if(snap.open <= 0.0 || snap.ask <= 0.0 || snap.bid <= 0.0)
            return false;
        }

      double touchFloor = touchToleranceAtrMul * atrBase;

      SLevel bestSell, bestBuy;
      ZeroMemory(bestSell);
      ZeroMemory(bestBuy);
      bool   haveSell = allowSell && FindTouchedLevel(false, repo, mode, snap, touchFloor, maxLevelScore, bestSell);
      bool   haveBuy  = allowBuy  && FindTouchedLevel(true,  repo, mode, snap, touchFloor, maxLevelScore, bestBuy);

      if(!haveSell && !haveBuy)
         return false;

      //--- Filtro RSI(14), aplicado a cada lado ANTES del desempate: si el mejor nivel queda
      //--- vetado, el del lado opuesto (si tocó) sigue siendo operable. Solo se consulta
      //--- cuando hay un toque, y cada rechazo se informa al usuario.
      double rsi;
      if(!rsiFilter.GetValue(rsi))
        {
         NoticeOncePerBar(NP_NOTICE_RSI_DATA, baseTf, "NP_CB | Operación omitida: RSI(14) aún sin datos suficientes");
         return false;
        }
      if(haveSell && rsiFilter.IsSellBlocked(rsi))
        {
         NoticeOncePerBar(NP_NOTICE_SELL_RSI, baseTf,
                          "NP_CB | Venta omitida por RSI(14)=" + DoubleToString(rsi, 2) + " < " +
                          DoubleToString(NP_RSI_OVERSOLD, 0) + " (sobreventa) en la resistencia " +
                          DoubleToString(bestSell.price, _Digits));
         haveSell = false;
        }
      if(haveBuy && rsiFilter.IsBuyBlocked(rsi))
        {
         NoticeOncePerBar(NP_NOTICE_BUY_RSI, baseTf,
                          "NP_CB | Compra omitida por RSI(14)=" + DoubleToString(rsi, 2) + " > " +
                          DoubleToString(NP_RSI_OVERBOUGHT, 0) + " (sobrecompra) en el soporte " +
                          DoubleToString(bestBuy.price, _Digits));
         haveBuy = false;
        }

      if(!haveSell && !haveBuy)
         return false;

      //--- Desempate: si ambos lados dispararon a la vez, gana el mejor puntaje
      bool pickSell = haveSell && (!haveBuy || bestSell.score <= bestBuy.score);
      directionOut      = pickSell ? -1 : 1;
      triggeredLevelOut = pickSell ? bestSell.price : bestBuy.price;
      return true;
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CTrailingManager: trailing stop con control de diferencia
//==================================================================+

//--- Foto de una posición propia, tomada al inicio de cada gestión
struct SOwnPosition
  {
   ulong            ticket;
   bool             isBuy;
   double           profit;      // beneficio flotante + swap, en moneda de la cuenta
   double           openPrice;
   double           sl;
  };

//+------------------------------------------------------------------+
//| CTrailingManager: único mecanismo de cierre del EA.               |
//|                                                                   |
//| Actúa sobre UNA posición por tick: la de mayor beneficio flotante |
//| entre las que pueden llevar SL sin romper InpMaxImbalance.        |
//|                                                                   |
//| Cuando el SL de una posición la cierra, su clase pierde una       |
//| posición. Si esa clase es la minoritaria, la diferencia crece.    |
//| Para que eso nunca supere el máximo, una clase solo puede tener   |
//| tantas posiciones con SL como permita la diferencia resultante    |
//| (peor caso: todas se cierran). Con la diferencia ya en el máximo, |
//| la clase minoritaria no admite ningún SL y se retiran los que     |
//| tuviera. Si la diferencia ya excede el máximo (p. ej. por cambiar |
//| el input), el límite efectivo es la diferencia actual: nunca se   |
//| permite empeorarla.                                               |
//+------------------------------------------------------------------+
class CTrailingManager
  {
private:
   long              m_magicNumber;
   ENUM_TIMEFRAMES   m_baseTf;
   double            m_triggerAtrMul;
   double            m_trailingAtrMul;
   double            m_stepAtrMul;
   int               m_maxImbalance;
   bool              m_verboseLog;

   //--- true si el SL o TP VIGENTE está dentro de la zona de congelamiento del bróker:
   //--- en ese caso el servidor rechaza cualquier modificación (retcode 10029).
   bool              IsFrozen(double refPrice, double currentSL, double currentTP)
     {
      double freeze = GetFreezeDistance();
      if(freeze <= 0.0)
         return false;
      if(currentSL > 0.0 && MathAbs(refPrice - currentSL) <= freeze)
         return true;
      if(currentTP > 0.0 && MathAbs(refPrice - currentTP) <= freeze)
         return true;
      return false;
     }

   void              LoadOwnPositions(SOwnPosition &out[], int &buys, int &sells)
     {
      ArrayResize(out, 0);
      buys  = 0;
      sells = 0;

      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         ulong ticket = SelectOwnPosition(i, m_magicNumber);
         if(ticket == 0)
            continue;

         int n = ArraySize(out);
         ArrayResize(out, n + 1, 16);
         out[n].ticket    = ticket;
         out[n].isBuy     = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
         out[n].profit    = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
         out[n].openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
         out[n].sl        = PositionGetDouble(POSITION_SL);

         if(out[n].isBuy)
            buys++;
         else
            sells++;
        }
     }

   int               CountStopped(const SOwnPosition &positions[], bool isBuy)
     {
      int count = 0;
      for(int i = 0; i < ArraySize(positions); i++)
         if(positions[i].isBuy == isBuy && positions[i].sl > 0.0)
            count++;
      return count;
     }

   //--- ¿Puede la clase 'isBuy' tener 'stoppedInClass' posiciones con SL? Se evalúa el peor
   //--- caso: que todas se cierren a la vez.
   bool              IsStopCountAllowed(bool isBuy, int buys, int sells, int stoppedInClass)
     {
      int own     = isBuy ? buys : sells;
      int other   = isBuy ? sells : buys;
      int limit   = MathMax(m_maxImbalance, MathAbs(buys - sells));
      int outcome = MathAbs((own - stoppedInClass) - other);
      return outcome <= limit;
     }

   //--- Posición con SL de la clase indicada y menor beneficio flotante; -1 si no hay
   int               LowestProfitStopped(const SOwnPosition &positions[], bool isBuy)
     {
      int best = -1;
      for(int i = 0; i < ArraySize(positions); i++)
        {
         if(positions[i].isBuy != isBuy || positions[i].sl <= 0.0)
            continue;
         if(best < 0 || positions[i].profit < positions[best].profit)
            best = i;
        }
      return best;
     }

   bool              RemoveStop(CTrade &trade, const SOwnPosition &pos)
     {
      if(!PositionSelectByTicket(pos.ticket))
         return true; // ya no existe: nada que retirar

      double currentTP = PositionGetDouble(POSITION_TP);
      if(IsFrozen(GetStopReferencePrice(pos.isBuy), pos.sl, currentTP))
         return false; // se reintenta en el próximo tick

      if(!trade.PositionModify(pos.ticket, 0.0, currentTP))
        {
         Print(__FUNCTION__, ": fallo al retirar el SL de la posición #", pos.ticket,
               ", retcode=", trade.ResultRetcode(), " desc=", trade.ResultRetcodeDescription());
         return false;
        }

      if(m_verboseLog)
         Print("NP_CB | SL retirado de la posición #", pos.ticket, " (",
               (pos.isBuy ? "compra" : "venta"),
               "): cerrarla llevaría la diferencia entre compras y ventas por encima del máximo (",
               m_maxImbalance, ")");
      return true;
     }

   //--- Retira los SL que, de ejecutarse, dejarían la diferencia por encima del máximo.
   //--- Primero los de menor beneficio. Devuelve false si algún retiro falló.
   bool              EnforceImbalanceOnStops(CTrade &trade, SOwnPosition &positions[], int buys, int sells)
     {
      bool allRemoved = true;

      for(int cls = 0; cls < 2; cls++)
        {
         bool isBuy   = (cls == 0);
         int  stopped = CountStopped(positions, isBuy);

         while(stopped > 0 && !IsStopCountAllowed(isBuy, buys, sells, stopped))
           {
            int idx = LowestProfitStopped(positions, isBuy);
            if(idx < 0)
               break;

            if(!RemoveStop(trade, positions[idx]))
               allRemoved = false;

            //--- Se descarta de la foto aunque falle, para que el bucle termine; si falló,
            //--- Manage() no coloca ningún SL nuevo en este tick.
            positions[idx].sl = 0.0;
            stopped--;
           }
        }
      return allRemoved;
     }

   //--- Mejor candidata al trailing: mayor beneficio flotante entre las posiciones cuyo
   //--- SL (nuevo o ya existente) respeta el máximo de diferencia. -1 si ninguna.
   int               SelectCandidate(const SOwnPosition &positions[], int buys, int sells)
     {
      int stoppedBuys  = CountStopped(positions, true);
      int stoppedSells = CountStopped(positions, false);

      int best = -1;
      for(int i = 0; i < ArraySize(positions); i++)
        {
         int stoppedInClass = positions[i].isBuy ? stoppedBuys : stoppedSells;
         if(positions[i].sl <= 0.0)
            stoppedInClass++; // colocarle SL suma una posición con SL a su clase

         if(!IsStopCountAllowed(positions[i].isBuy, buys, sells, stoppedInClass))
            continue;

         if(best < 0 || positions[i].profit > positions[best].profit)
            best = i;
        }
      return best;
     }

   //--- Mueve el SL de la posición elegida: una vez superado el gatillo, sigue al precio a
   //--- 'm_trailingAtrMul' de distancia, solo a favor y solo si la mejora supera el paso
   //--- mínimo. Nunca coloca un SL que fije una pérdida (por detrás del precio de apertura).
   void              ApplyTrailing(CTrade &trade, const SOwnPosition &pos, double atrValue)
     {
      if(!PositionSelectByTicket(pos.ticket))
         return;

      double refPrice       = GetStopReferencePrice(pos.isBuy);
      double currentTP      = PositionGetDouble(POSITION_TP);
      double profitDistance = pos.isBuy ? (refPrice - pos.openPrice) : (pos.openPrice - refPrice);

      if(profitDistance < m_triggerAtrMul * atrValue)
         return;

      if(IsFrozen(refPrice, pos.sl, currentTP))
         return;

      double candidate = pos.isBuy ? refPrice - m_trailingAtrMul * atrValue
                                   : refPrice + m_trailingAtrMul * atrValue;

      if(pos.sl > 0.0)
        {
         double improvement = pos.isBuy ? (candidate - pos.sl) : (pos.sl - candidate);
         if(improvement <= 0.0 || improvement < m_stepAtrMul * atrValue)
            return;
        }

      //--- El SL debe ir al tick del instrumento: un valor derivado de ATR casi nunca
      //--- es múltiplo de SYMBOL_TRADE_TICK_SIZE y el servidor lo rechazaría.
      candidate = NormalizePriceToTick(candidate);
      if(candidate == pos.sl)
         return;

      bool locksLoss = pos.isBuy ? (candidate < pos.openPrice) : (candidate > pos.openPrice);
      if(locksLoss)
         return;

      //--- Si el candidato queda más cerca del precio de lo que el bróker permite, se omite
      //--- el ajuste y se reintenta cuando el precio se aleje.
      if(!IsStopDistanceValid(pos.isBuy, true, refPrice, candidate))
         return;

      if(!trade.PositionModify(pos.ticket, candidate, currentTP))
        {
         Print(__FUNCTION__, ": fallo al modificar SL de la posición #", pos.ticket,
               ", retcode=", trade.ResultRetcode(), " desc=", trade.ResultRetcodeDescription());
        }
     }

public:
                     CTrailingManager(void) : m_magicNumber(0),
                                               m_baseTf(PERIOD_CURRENT),
                                               m_triggerAtrMul(0), m_trailingAtrMul(0), m_stepAtrMul(0),
                                               m_maxImbalance(1), m_verboseLog(false) {}

   void              Init(long magicNumber, ENUM_TIMEFRAMES baseTf,
                           double triggerAtrMul, double trailingAtrMul, double stepAtrMul,
                           int maxImbalance, bool verboseLog)
     {
      m_magicNumber    = magicNumber;
      m_baseTf         = baseTf;
      m_triggerAtrMul  = triggerAtrMul;
      m_trailingAtrMul = trailingAtrMul;
      m_stepAtrMul     = stepAtrMul;
      m_maxImbalance   = maxImbalance;
      m_verboseLog     = verboseLog;
     }

   //--- Corre en cada tick: primero hace cumplir el máximo de diferencia sobre los SL ya
   //--- colocados y después mueve el trailing de UNA posición. El ATR usado es el de la vela
   //--- EN FORMACIÓN (shift 0) de la TF base: esta gestión corre en cada tick, no solo al
   //--- cierre de vela.
   void              Manage(CTrade &trade, CAtrProvider &atr)
     {
      if(!IsAutoTradingAllowed())
         return; // cualquier PositionModify fallaría; se reintenta cuando se habilite

      SOwnPosition positions[];
      int          buys, sells;
      LoadOwnPositions(positions, buys, sells);
      if(ArraySize(positions) == 0)
         return;

      if(!EnforceImbalanceOnStops(trade, positions, buys, sells))
         return;

      //--- Un ATR no disponible no debe traducirse en distancia 0 (dispararía el trailing
      //--- de inmediato); se aborta la gestión de este tick y se reintenta en el próximo.
      double atrValue = 0.0;
      if(!atr.GetValue(m_baseTf, 0, atrValue) || atrValue <= 0.0)
         return;

      int candidate = SelectCandidate(positions, buys, sells);
      if(candidate < 0)
         return;

      ApplyTrailing(trade, positions[candidate], atrValue);
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CCycleManager: ciclos por objetivo de beneficio
//==================================================================+

//+------------------------------------------------------------------+
//| CCycleManager: sin SL ni TP no hay forma de liberar posiciones    |
//| atrapadas, así que el EA trabaja por ciclos. Un ciclo parte de un |
//| capital base (el equity al iniciarlo) y termina cuando el         |
//| beneficio acumulado alcanza InpTargetProfitPercent de ese capital:|
//| se cierra todo y comienza otro ciclo con el equity de ese        |
//| momento.                                                          |
//|                                                                   |
//| El beneficio del ciclo se mide solo sobre las operaciones propias |
//| (símbolo + magic): deals cerrados desde el inicio del ciclo       |
//| (beneficio + swap + comisión + fee, de entradas y salidas) más el |
//| flotante de las posiciones abiertas. Así no lo alteran depósitos, |
//| retiros ni otros EAs de la misma cuenta.                          |
//|                                                                   |
//| El capital base y el inicio del ciclo se guardan en variables     |
//| globales del terminal. Al reiniciar el EA se retoma el ciclo solo |
//| si quedan posiciones propias abiertas; si no, se inicia uno nuevo.|
//+------------------------------------------------------------------+
class CCycleManager
  {
private:
   long              m_magicNumber;
   double            m_targetPercent;
   bool              m_verboseLog;
   string            m_keyCapital;
   string            m_keyStart;

   double            m_baseCapital;
   datetime          m_startTime;
   bool              m_closing;

   //--- Caché del neto de deals cerrados: HistorySelect en cada tick es demasiado caro. Se
   //--- recalcula solo cuando aparece un deal nuevo o cambia la cantidad de posiciones.
   bool              m_historyDirty;
   double            m_closedNet;
   datetime          m_lastDealTime;
   int               m_lastOwnCount;

   int               CountOwn(void)
     {
      int count = 0;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
         if(SelectOwnPosition(i, m_magicNumber) != 0)
            count++;
      return count;
     }

   double            FloatingNet(void)
     {
      double net = 0.0;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         if(SelectOwnPosition(i, m_magicNumber) == 0)
            continue;
         net += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
        }
      return net;
     }

   bool              RefreshClosedNet(void)
     {
      if(!HistorySelect(m_startTime, TimeCurrent() + 86400))
        {
         Print(__FUNCTION__, ": HistorySelect falló, code=", GetLastError());
         return false;
        }

      double   net      = 0.0;
      datetime lastTime = 0;
      int      total    = HistoryDealsTotal();
      for(int i = 0; i < total; i++)
        {
         ulong ticket = HistoryDealGetTicket(i);
         if(ticket == 0)
            continue;
         if(HistoryDealGetInteger(ticket, DEAL_MAGIC) != m_magicNumber)
            continue;
         if(HistoryDealGetString(ticket, DEAL_SYMBOL) != _Symbol)
            continue;

         long type = HistoryDealGetInteger(ticket, DEAL_TYPE);
         if(type != DEAL_TYPE_BUY && type != DEAL_TYPE_SELL)
            continue;

         net += HistoryDealGetDouble(ticket, DEAL_PROFIT)
                + HistoryDealGetDouble(ticket, DEAL_SWAP)
                + HistoryDealGetDouble(ticket, DEAL_COMMISSION)
                + HistoryDealGetDouble(ticket, DEAL_FEE);

         datetime dealTime = (datetime)HistoryDealGetInteger(ticket, DEAL_TIME);
         if(dealTime > lastTime)
            lastTime = dealTime;
        }

      m_closedNet    = net;
      m_lastDealTime = lastTime;
      m_historyDirty = false;
      return true;
     }

   void              StartCycle(datetime startTime)
     {
      m_baseCapital  = AccountInfoDouble(ACCOUNT_EQUITY);
      m_startTime    = startTime;
      m_closing      = false;
      m_historyDirty = true;
      m_closedNet    = 0.0;
      m_lastOwnCount = -1;

      GlobalVariableSet(m_keyCapital, m_baseCapital);
      GlobalVariableSet(m_keyStart, (double)m_startTime);

      Print("NP_CB | Ciclo nuevo | capital base=", DoubleToString(m_baseCapital, 2),
            " objetivo de beneficio=", DoubleToString(TargetMoney(), 2),
            " (", DoubleToString(m_targetPercent, 2), "%) capital objetivo=",
            DoubleToString(m_baseCapital + TargetMoney(), 2));
     }

   //--- Fecha de la primera posición propia abierta; 0 si no hay ninguna
   datetime          EarliestOwnPositionTime(void)
     {
      datetime earliest = 0;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         if(SelectOwnPosition(i, m_magicNumber) == 0)
            continue;
         datetime opened = (datetime)PositionGetInteger(POSITION_TIME);
         if(earliest == 0 || opened < earliest)
            earliest = opened;
        }
      return earliest;
     }

   void              CloseAllOwn(CTrade &trade)
     {
      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         ulong ticket = SelectOwnPosition(i, m_magicNumber);
         if(ticket == 0)
            continue;

         if(!trade.PositionClose(ticket))
            Print(__FUNCTION__, ": fallo al cerrar la posición #", ticket,
                  ", retcode=", trade.ResultRetcode(), " desc=", trade.ResultRetcodeDescription());
        }
     }

   void              FinishCycle(void)
     {
      m_historyDirty = true;
      double finalProfit = CycleProfit();

      //--- El ciclo siguiente empieza un segundo después del último deal propio: los deals
      //--- de cierre del ciclo que termina no deben contarse en el nuevo.
      datetime nextStart = (m_lastDealTime > 0) ? m_lastDealTime + 1 : TimeCurrent();

      Print("NP_CB | Ciclo completado | beneficio=", DoubleToString(finalProfit, 2),
            " sobre capital base=", DoubleToString(m_baseCapital, 2));

      StartCycle(nextStart);
     }

public:
                     CCycleManager(void) : m_magicNumber(0), m_targetPercent(0.0), m_verboseLog(false),
                                            m_baseCapital(0.0), m_startTime(0), m_closing(false),
                                            m_historyDirty(true), m_closedNet(0.0), m_lastDealTime(0),
                                            m_lastOwnCount(-1) {}

   bool              Init(long magicNumber, double targetPercent, bool verboseLog)
     {
      m_magicNumber   = magicNumber;
      m_targetPercent = targetPercent;
      m_verboseLog    = verboseLog;
      m_keyCapital    = StringFormat("NPCB_%I64d_%s_Capital", magicNumber, _Symbol);
      m_keyStart      = StringFormat("NPCB_%I64d_%s_Start", magicNumber, _Symbol);

      //--- En el Probador las variables globales no deben arrastrar estado entre pasadas
      bool canResume = !MQLInfoInteger(MQL_TESTER) && CountOwn() > 0
                       && GlobalVariableCheck(m_keyCapital) && GlobalVariableCheck(m_keyStart);

      if(canResume)
        {
         m_baseCapital  = GlobalVariableGet(m_keyCapital);
         m_startTime    = (datetime)(long)GlobalVariableGet(m_keyStart);
         m_closing      = false;
         m_historyDirty = true;
         m_lastOwnCount = -1;

         if(m_baseCapital > 0.0 && m_startTime > 0)
           {
            Print("NP_CB | Ciclo retomado | capital base=", DoubleToString(m_baseCapital, 2),
                  " objetivo de beneficio=", DoubleToString(TargetMoney(), 2),
                  " inicio=", TimeToString(m_startTime));
            return true;
           }
        }

      datetime start = EarliestOwnPositionTime();
      StartCycle(start > 0 ? start : TimeCurrent());
      return (m_baseCapital > 0.0);
     }

   double            BaseCapital(void) const { return m_baseCapital; }
   double            TargetMoney(void) const { return m_baseCapital * m_targetPercent / 100.0; }
   bool              IsClosing(void)   const { return m_closing; }

   //--- Llamar cuando el terminal informa un deal nuevo (OnTradeTransaction)
   void              MarkHistoryDirty(void) { m_historyDirty = true; }

   double            CycleProfit(void)
     {
      int ownCount = CountOwn();
      if(ownCount != m_lastOwnCount)
        {
         m_lastOwnCount = ownCount;
         m_historyDirty = true;
        }

      if(m_historyDirty)
         RefreshClosedNet();

      return m_closedNet + FloatingNet();
     }

   //--- Corre en cada tick. Devuelve true mientras el ciclo se está cerrando: el llamador no
   //--- debe abrir ni gestionar posiciones hasta que vuelva a ser false.
   bool              Update(CTrade &trade)
     {
      if(!m_closing)
        {
         //--- Se evalúa también sin posiciones abiertas: el trailing puede cerrar la última
         //--- y dejar el beneficio ya realizado por encima del objetivo.
         double profit = CycleProfit();
         if(profit < TargetMoney())
            return false;

         m_closing = true;
         Print("NP_CB | Objetivo del ciclo alcanzado | beneficio=", DoubleToString(profit, 2),
               " objetivo=", DoubleToString(TargetMoney(), 2), " | cerrando todas las posiciones");
        }

      if(!IsAutoTradingAllowed())
         return true; // no se puede cerrar ahora; se reintenta cuando se habilite

      CloseAllOwn(trade);

      if(CountOwn() > 0)
         return true; // quedaron posiciones sin cerrar: se reintenta en el próximo tick

      FinishCycle();
      return false;
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CPositionSizer: lotaje fijo vs dinámico por capital base
//==================================================================+

//+------------------------------------------------------------------+
//|                                                 PositionSizer.mqh |
//|  CPositionSizer: lotaje fijo, o dinámico según el capital base   |
//|  del ciclo, normalizado a VOLUME_MIN/MAX/STEP. Sin SL no hay     |
//|  riesgo por operación que dimensionar. El capital base no cambia |
//|  durante el ciclo, así que todas sus operaciones usan el mismo   |
//|  lote.                                                           |
//+------------------------------------------------------------------+

//--- Tolerancia para comparar/redondear volúmenes: 0.3/0.1 = 2.9999999... en punto
//--- flotante, y un MathFloor directo lo convertiría en 2 pasos en vez de 3.
#define SRMTF_VOLUME_EPSILON 1.0e-8

class CPositionSizer
  {
private:
   ENUM_LOT_MODE     m_mode;
   double            m_fixedLots;
   double            m_capitalPerMinLot;

   double            GetLotStep(void)
     {
      double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
      double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

      //--- lotStep en 0 (símbolo mal configurado) daría inf en la división y NaN al
      //--- multiplicar, y el NaN se propagaría hasta el volumen de la orden.
      if(lotStep <= 0.0)
         lotStep = minLot > 0.0 ? minLot : 0.01;
      return lotStep;
     }

   double            NormalizeLots(double lots)
     {
      double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
      double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
      double lotStep = GetLotStep();
      int    digits  = (int)MathMax(0.0, MathCeil(-MathLog10(lotStep) - SRMTF_VOLUME_EPSILON));

      double normalized = NormalizeDouble(MathFloor(lots / lotStep + SRMTF_VOLUME_EPSILON) * lotStep, digits);
      return MathMax(minLot, MathMin(maxLot, normalized));
     }

public:
                     CPositionSizer(void) : m_mode(LOT_MODE_FIXED), m_fixedLots(0.10), m_capitalPerMinLot(1000.0) {}

   void              Init(ENUM_LOT_MODE mode, double fixedLots, double capitalPerMinLot)
     {
      m_mode             = mode;
      m_fixedLots        = fixedLots;
      m_capitalPerMinLot = capitalPerMinLot;
     }

   //--- En modo dinámico: lote = capital base / capital por lote mínimo x lote mínimo del
   //--- símbolo. Un resultado bajo el mínimo se eleva al mínimo del símbolo.
   bool              GetLots(double baseCapital, double &lotsOut)
     {
      double rawLots = m_fixedLots;

      if(m_mode == LOT_MODE_DYNAMIC)
        {
         if(baseCapital <= 0.0)
           {
            Print(__FUNCTION__, ": capital base no positivo (", DoubleToString(baseCapital, 2), ")");
            return false;
           }
         rawLots = baseCapital / m_capitalPerMinLot * SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
        }

      lotsOut = NormalizeLots(rawLots);
      return (lotsOut > 0.0);
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| SECCION - CLevelRenderer: dibujo de niveles
//==================================================================+

//+------------------------------------------------------------------+
//|                                                 LevelRenderer.mqh |
//|  CLevelRenderer: dibuja los niveles seleccionados en el gráfico. |
//|  Hito de validación visual de la estrategia (ver PLAN.md §6/§8). |
//|  Todos los objetos llevan prefijo SRMTF_ y se limpian por        |
//|  completo antes de cada redibujo y en OnDeinit.                   |
//+------------------------------------------------------------------+


#define SRMTF_OBJ_PREFIX "NPCB_"

class CLevelRenderer
  {
private:
   bool              m_drawLevels;
   color             m_colorSupport;
   color             m_colorResistance;

   void              DrawOneLevel(const SLevel &lvl, int rankWithinSide, color clr)
     {
      string tag  = lvl.isResistance ? "R" : "S";
      string base = SRMTF_OBJ_PREFIX + tag + IntegerToString(rankWithinSide);

      string lineName = base + "_line";
      if(ObjectFind(0, lineName) < 0)
         ObjectCreate(0, lineName, OBJ_HLINE, 0, 0, lvl.price);
      else
         ObjectSetDouble(0, lineName, OBJPROP_PRICE, lvl.price);

      ObjectSetInteger(0, lineName, OBJPROP_COLOR, clr);
      ObjectSetInteger(0, lineName, OBJPROP_STYLE, STYLE_DASH); // "--" en vez de línea sólida
      //--- grosor proporcional al ranking: el mejor nivel del lado (rank 0) se dibuja más grueso
      int width = MathMax(1, 4 - rankWithinSide);
      ObjectSetInteger(0, lineName, OBJPROP_WIDTH, width);
      ObjectSetInteger(0, lineName, OBJPROP_BACK, true);
      ObjectSetInteger(0, lineName, OBJPROP_SELECTABLE, false);

      //--- "Toques-Temporalidades-Puntaje" ya no se dibuja siempre visible en el gráfico:
      //--- se deja como tooltip de la propia línea (OBJPROP_TOOLTIP), visible solo al
      //--- pasar el mouse por encima. Se omite si es soporte o resistencia porque ya es
      //--- obvio por el color y la posición de la línea respecto al precio. La temporalidad
      //--- usa tfMask (no lvl.timeframe): tras la fusión por confluencia, tfMask lista TODAS
      //--- las TFs que aportaron a esta línea (p.ej. "M15+H1+H4"), mientras que lvl.timeframe
      //--- solo guarda una referencia informativa del primer candidato fusionado — engañoso
      //--- aquí. Toques usa el conteo ENTERO de velas distintas (lvl.touchCandles), no el
      //--- N_eff ponderado que usa el puntaje internamente — pensado para un usuario que no
      //--- conoce el algoritmo: "8 velas tocaron esta zona" se lee sin explicación.
      string tooltip = StringFormat("Precio: %s, Toques: %d, Temporalidad: %s, Puntaje: %.4f",
                                     DoubleToString(lvl.price, _Digits), lvl.touchCandles,
                                     TfMaskToLabel(lvl.tfMask), lvl.score);
      ObjectSetString(0, lineName, OBJPROP_TOOLTIP, tooltip);
     }

public:
                     CLevelRenderer(void) : m_drawLevels(true),
                                             m_colorSupport(clrLimeGreen), m_colorResistance(clrTomato) {}

   void              Init(bool drawLevels, color colorSupport, color colorResistance)
     {
      m_drawLevels      = drawLevels;
      m_colorSupport    = colorSupport;
      m_colorResistance = colorResistance;
     }

   void              Clear(void)
     {
      ObjectsDeleteAll(0, SRMTF_OBJ_PREFIX);
     }

   void              Redraw(SLevel &resistances[], SLevel &supports[])
     {
      Clear();
      if(!m_drawLevels)
         return;

      int resCount = ArraySize(resistances);
      for(int i = 0; i < resCount; i++)
         DrawOneLevel(resistances[i], i, m_colorResistance);

      int supCount = ArraySize(supports);
      for(int i = 0; i < supCount; i++)
         DrawOneLevel(supports[i], i, m_colorSupport);

      ChartRedraw(0);
     }

   void              Deinit(void)
     {
      Clear();
      ChartRedraw(0);
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| ORQUESTADOR - SExpertConfig + CExpertAdvisor
//==================================================================+

//+------------------------------------------------------------------+
//| SExpertConfig: agrupa los inputs del .mq5 en un solo struct, que |
//| se arma una vez en OnInit y se pasa por referencia.              |
//+------------------------------------------------------------------+
struct SExpertConfig
  {
   //--- General
   long                  magicNumber;
   int                   slippage;
   ENUM_TIMEFRAMES       baseTimeframe;  // PERIOD_CURRENT se resuelve a _Period antes de llegar aquí
   bool                  verboseLog;
   double                minEntryDistanceAtrMul; // distancia mínima (x ATR base) frente a una posición propia de la misma clase (0 = sin mínimo)
   double                maxSpreadAtrMul;        // spread máximo (x ATR base) para abrir (0 = sin filtro)

   //--- Detección de niveles / Clustering (KDE)
   int                   barsToAnalyze;
   int                   minTouches;
   double                kdeBandwidthAtrMul;
   int                   kdeGridNodes;
   double                minDensityRatio;
   double                zoneWidthAtrMul;

   //--- Puntaje
   double                relevanceRangeAtrMul;
   double                minWeight;
   double                distPenaltyLambda;
   double                touchExponent;
   double                minSigmaAtr;
   double                timeDecayHalfLife;

   //--- Multi-temporalidad
   double                tfExponent;
   double                mergeToleranceAtrMul;
   double                confluenceBonus;

   //--- Selección de líneas
   int                   maxLinesAbove;
   int                   maxLinesBelow;
   double                minSeparationAtrMul;

   //--- Señal
   ENUM_ENTRY_MODE       entryMode;
   double                touchToleranceAtrMul;
   double                maxLevelScore;          // niveles con puntaje >= a este valor no se operan (0 = sin filtro)

   //--- Filtro de volumen
   int                   volumePeriod;
   bool                  useRealVolumeIfAvailable;

   //--- ATR
   int                   atrPeriod;

   //--- Control de exposición
   int                   maxImbalance;

   //--- Trailing Stop
   double                trailingTriggerAtrMul;
   double                trailingAtrMul;
   double                trailingStepAtrMul;

   //--- Ciclo
   double                targetProfitPercent;

   //--- Lotaje
   ENUM_LOT_MODE         lotMode;
   double                fixedLots;
   double                capitalPerMinLot;

   //--- Visualización
   bool                  drawLevels;
   color                 colorSupport;
   color                 colorResistance;
  };

//+------------------------------------------------------------------+
//| CExpertAdvisor                                                    |
//+------------------------------------------------------------------+
class CExpertAdvisor
  {
private:
   CTrade            m_trade;
   CBarMonitor       m_baseBarMonitor;
   CAtrProvider      m_atr;
   CLevelRepository  m_repo;
   CLevelRenderer    m_renderer;
   CSignalEngine     m_signalEngine;
   CVolumeFilter     m_volFilter;
   CRsiFilter        m_rsiFilter;
   CTrailingManager  m_trailing;
   CCycleManager     m_cycle;
   CPositionSizer    m_sizer;

   SExpertConfig     m_cfg;
   bool              m_levelsReady;
   datetime          m_lastImbalanceNoticeBar;

   //--- Vuelca a Print() los niveles seleccionados y las componentes de su puntaje.
   void              LogSelectedLevels(void)
     {
      SLevel res[], sup[];
      m_repo.GetResistances(res);
      m_repo.GetSupports(sup);

      Print("NP_CB | Resistencias seleccionadas: ", ArraySize(res));
      for(int i = 0; i < ArraySize(res); i++)
         Print("  R", i, " price=", DoubleToString(res[i].price, _Digits),
               " score=", DoubleToString(res[i].score, 5),
               " toques_efectivos=", DoubleToString(res[i].effTouches, 2),
               " confluencia=", res[i].confluence, " (", TfMaskToLabel(res[i].tfMask), ")");

      Print("NP_CB | Soportes seleccionados: ", ArraySize(sup));
      for(int i = 0; i < ArraySize(sup); i++)
         Print("  S", i, " price=", DoubleToString(sup[i].price, _Digits),
               " score=", DoubleToString(sup[i].score, 5),
               " toques_efectivos=", DoubleToString(sup[i].effTouches, 2),
               " confluencia=", sup[i].confluence, " (", TfMaskToLabel(sup[i].tfMask), ")");
     }

   //--- true si 'candidatePrice' queda a MÁS de 'minDistance' de toda posición propia ya
   //--- abierta de la misma clase (compra o venta). Evita acumular operaciones casi al mismo
   //--- precio; las de la clase contraria no cuentan. 'minDistance' <= 0 desactiva el chequeo.
   bool              IsFarEnoughFromSameClass(bool isBuy, double candidatePrice, double minDistance)
     {
      if(minDistance <= 0.0)
         return true;

      ENUM_POSITION_TYPE sameType = isBuy ? POSITION_TYPE_BUY : POSITION_TYPE_SELL;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         if(SelectOwnPosition(i, m_cfg.magicNumber) == 0)
            continue;
         if(PositionGetInteger(POSITION_TYPE) != sameType)
            continue;

         if(MathAbs(candidatePrice - PositionGetDouble(POSITION_PRICE_OPEN)) <= minDistance)
            return false;
        }

      return true;
     }

   //--- Margen libre suficiente para 'lots'. Con varias posiciones abiertas, enviar la
   //--- orden sin verificarlo termina en retcode 10019 (fondos insuficientes) repetido.
   bool              HasFreeMarginFor(bool isBuy, double lots, double price)
     {
      double margin = 0.0;
      if(!OrderCalcMargin(isBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, lots, price, margin))
        {
         Print(__FUNCTION__, ": OrderCalcMargin falló, code=", GetLastError());
         return false;
        }
      return margin <= AccountInfoDouble(ACCOUNT_MARGIN_FREE);
     }

   //--- Abre la operación sin SL ni TP: la salida es exclusivamente el trailing stop.
   bool              OpenPosition(int direction)
     {
      bool   isBuy = (direction == 1);

      if(!IsSymbolOpenAllowed(isBuy))
        {
         if(m_cfg.verboseLog)
            Print(__FUNCTION__, ": el símbolo no admite abrir ", (isBuy ? "compras" : "ventas"),
                  " en este momento (modo de trading del símbolo); se omite la operación");
         return false;
        }

      double price = isBuy ? SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID);

      double lots;
      if(!m_sizer.GetLots(m_cycle.BaseCapital(), lots))
         return false;

      if(!HasFreeMarginFor(isBuy, lots, price))
        {
         if(m_cfg.verboseLog)
            Print(__FUNCTION__, ": margen libre insuficiente para ", DoubleToString(lots, 2),
                  " lotes; se omite la operación");
         return false;
        }

      bool result = isBuy ? m_trade.Buy(lots, _Symbol, price, 0.0, 0.0)
                           : m_trade.Sell(lots, _Symbol, price, 0.0, 0.0);

      //--- OrderSend puede devolver true con un retcode que no es ejecución: solo DONE,
      //--- DONE_PARTIAL o PLACED significan que hay posición.
      uint retcode = m_trade.ResultRetcode();
      result = result && (retcode == TRADE_RETCODE_DONE || retcode == TRADE_RETCODE_DONE_PARTIAL
                          || retcode == TRADE_RETCODE_PLACED);

      if(!result)
        {
         Print(__FUNCTION__, ": fallo al enviar orden, retcode=", m_trade.ResultRetcode(),
               " desc=", m_trade.ResultRetcodeDescription());
         return false;
        }

      return true;
     }

   //--- Avisa (en verbose, una vez por vela base) que el límite de diferencia bloquea un lado
   void              NoticeImbalanceBlock(int buys, int sells, bool buyBlocked, bool sellBlocked)
     {
      if(!m_cfg.verboseLog || (!buyBlocked && !sellBlocked))
         return;

      datetime barTime = iTime(_Symbol, m_cfg.baseTimeframe, 0);
      if(barTime == m_lastImbalanceNoticeBar)
         return;
      m_lastImbalanceNoticeBar = barTime;

      Print("NP_CB | Límite de diferencia alcanzado (máx. ", m_cfg.maxImbalance, "): compras=", buys,
            " ventas=", sells, " | se bloquean las ", (buyBlocked ? "compras" : "ventas"));
     }

public:
   bool              Init(const SExpertConfig &cfg)
     {
      m_cfg                    = cfg;
      m_levelsReady            = false;
      m_lastImbalanceNoticeBar = 0;

      //--- Validaciones de configuración inválida: fallar explícito en OnInit, nunca asumir
      //--- un valor por defecto silencioso.
      if(m_cfg.maxLinesAbove + m_cfg.maxLinesBelow <= 0)
        {
         Print(__FUNCTION__, ": InpMaxLinesAbove e InpMaxLinesBelow son 0: no habría ningún nivel donde operar");
         return false;
        }

      if(m_cfg.volumePeriod < 1)
        {
         Print(__FUNCTION__, ": InpVolumePeriod debe ser mayor o igual a 1");
         return false;
        }

      if(m_cfg.maxLevelScore < 0.0)
        {
         Print(__FUNCTION__, ": InpMaxLevelScore no puede ser negativo (0 = sin filtro)");
         return false;
        }

      if(m_cfg.minEntryDistanceAtrMul < 0.0 || m_cfg.maxSpreadAtrMul < 0.0
         || m_cfg.trailingStepAtrMul < 0.0 || m_cfg.timeDecayHalfLife < 0.0 || m_cfg.minSeparationAtrMul < 0.0)
        {
         Print(__FUNCTION__, ": InpMinEntryDistanceAtr, InpMaxSpreadAtr, InpTrailingStepAtrMultiplier, "
               "InpTimeDecayHalfLife e InpMinSeparationAtr no pueden ser negativos");
         return false;
        }

      if(m_cfg.maxImbalance < 1)
        {
         Print(__FUNCTION__, ": InpMaxImbalance debe ser mayor o igual a 1");
         return false;
        }

      if(m_cfg.targetProfitPercent <= 0.0)
        {
         Print(__FUNCTION__, ": InpTargetProfitPercent debe ser mayor que 0");
         return false;
        }

      //--- El trailing es el único cierre: sin él las posiciones no se cerrarían nunca.
      if(m_cfg.trailingTriggerAtrMul <= 0.0 || m_cfg.trailingAtrMul <= 0.0)
        {
         Print(__FUNCTION__, ": InpTrailingTriggerAtrMultiplier e InpTrailingAtrMultiplier deben ser mayores que 0");
         return false;
        }

      //--- Con distancia mayor que el gatillo, el primer SL quedaría por detrás del precio de
      //--- apertura y fijaría una pérdida; el trailing lo descartaría siempre.
      if(m_cfg.trailingAtrMul > m_cfg.trailingTriggerAtrMul)
        {
         Print(__FUNCTION__, ": la distancia del trailing (", DoubleToString(m_cfg.trailingAtrMul, 4),
               " x ATR) no puede ser mayor que su gatillo (", DoubleToString(m_cfg.trailingTriggerAtrMul, 4),
               " x ATR): el SL quedaría bajo el precio de apertura");
         return false;
        }

      if(m_cfg.lotMode == LOT_MODE_FIXED && m_cfg.fixedLots <= 0.0)
        {
         Print(__FUNCTION__, ": InpFixedLots debe ser mayor que 0");
         return false;
        }

      if(m_cfg.lotMode == LOT_MODE_DYNAMIC && m_cfg.capitalPerMinLot <= 0.0)
        {
         Print(__FUNCTION__, ": InpCapitalPerMinLot debe ser mayor que 0");
         return false;
        }

      //--- Las compras y ventas deben coexistir como posiciones independientes (cobertura).
      //--- En una cuenta de netting el servidor mantiene UNA posición neta por símbolo: una
      //--- venta con una compra abierta la reduciría o invertiría en vez de cubrirla.
      if((ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
        {
         Print(__FUNCTION__, ": esta estrategia requiere una cuenta de cobertura (hedging); "
               "esta cuenta es de netting y solo puede mantener una posición neta por símbolo");
         return false;
        }

      m_trade.SetExpertMagicNumber(m_cfg.magicNumber);
      m_trade.SetDeviationInPoints(m_cfg.slippage);
      //--- Modo de llenado leído del símbolo. Fijar FOK a ciegas hace que todas las
      //--- órdenes se rechacen con retcode 10030 en instrumentos que solo admiten IOC
      //--- o Return (ejecución por bolsa).
      m_trade.SetTypeFilling(SelectFillingMode());

      m_baseBarMonitor.Init(m_cfg.baseTimeframe);

      m_atr.SetPeriod(m_cfg.atrPeriod);
      if(!m_atr.Register(m_cfg.baseTimeframe))
         return false;

      if(!m_repo.Init(m_cfg.baseTimeframe,
                       m_cfg.barsToAnalyze, m_cfg.minTouches,
                       m_cfg.kdeBandwidthAtrMul, m_cfg.kdeGridNodes, m_cfg.minDensityRatio, m_cfg.zoneWidthAtrMul,
                       m_cfg.relevanceRangeAtrMul, m_cfg.minWeight, m_cfg.distPenaltyLambda,
                       m_cfg.touchExponent, m_cfg.minSigmaAtr, m_cfg.timeDecayHalfLife,
                       m_cfg.tfExponent, m_cfg.mergeToleranceAtrMul, m_cfg.confluenceBonus,
                       m_cfg.maxLinesAbove, m_cfg.maxLinesBelow, m_cfg.minSeparationAtrMul,
                       m_atr))
         return false;

      m_renderer.Init(m_cfg.drawLevels, m_cfg.colorSupport, m_cfg.colorResistance);

      m_volFilter.Init(m_cfg.baseTimeframe, m_cfg.volumePeriod, m_cfg.useRealVolumeIfAvailable);

      if(!m_rsiFilter.Init(m_cfg.baseTimeframe))
         return false;

      m_trailing.Init(m_cfg.magicNumber, m_cfg.baseTimeframe,
                       m_cfg.trailingTriggerAtrMul, m_cfg.trailingAtrMul, m_cfg.trailingStepAtrMul,
                       m_cfg.maxImbalance, m_cfg.verboseLog);

      m_sizer.Init(m_cfg.lotMode, m_cfg.fixedLots, m_cfg.capitalPerMinLot);

      if(!m_cycle.Init(m_cfg.magicNumber, m_cfg.targetProfitPercent, m_cfg.verboseLog))
         return false;

      return true;
     }

   void              Deinit(void)
     {
      m_atr.Deinit();
      m_rsiFilter.Deinit();
      m_renderer.Deinit();
     }

   void              OnDealAdded(void)
     {
      m_cycle.MarkHistoryDirty();
     }

   //--- Orden de cada tick: ciclo (puede cerrar todo) -> trailing -> niveles (solo en vela
   //--- nueva de la TF base: las zonas y niveles solo cambian entonces) -> señal de entrada.
   //--- La señal se evalúa al cierre de vela (ENTRY_CONFIRMED) o en cada tick (ENTRY_TICK).
   void              OnTick(void)
     {
      if(m_cycle.Update(m_trade))
         return; // ciclo cerrándose: no se abre ni se gestiona nada hasta terminar

      m_trailing.Manage(m_trade, m_atr);

      bool isNewBar = m_baseBarMonitor.IsNewBar();

      if(isNewBar)
        {
         //--- Los niveles de la vela anterior dejan de ser válidos desde ya: si el
         //--- recálculo falla más abajo, no se debe seguir operando sobre la selección
         //--- vieja. Solo un recálculo exitoso vuelve a habilitarlo.
         m_levelsReady = false;

         //--- Recalcula puntos+zonas de cada TF que tuvo vela nueva (caché por TF)
         m_repo.RefreshZones(m_atr);

         if(!m_repo.IsFullyReady())
            return; // historial insuficiente todavía en alguna TF activa; no se opera ni se dibuja

         //--- Los niveles se clasifican en soporte/resistencia contra el cierre de la última vela
         double currentPrice = iClose(_Symbol, m_cfg.baseTimeframe, 1);
         if(currentPrice <= 0.0)
            return;

         //--- Ajuste WLS + puntaje + escala por TF + fusión + selección
         if(!m_repo.RecomputeLevels(currentPrice, m_atr))
            return;

         SLevel resistances[], supports[];
         m_repo.GetResistances(resistances);
         m_repo.GetSupports(supports);
         m_renderer.Redraw(resistances, supports);

         if(m_cfg.verboseLog)
            LogSelectedLevels();

         m_levelsReady = true;
        }

      if(!m_levelsReady)
         return;

      if(m_cfg.entryMode == ENTRY_CONFIRMED && !isNewBar)
         return;

      if(!IsAutoTradingAllowed())
         return;

      double atrBase;
      if(!m_atr.GetValue(m_cfg.baseTimeframe, 1, atrBase) || atrBase <= 0.0)
         return;

      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

      //--- Filtro de spread opcional: un spread ensanchado (rollover, noticias) encarece la
      //--- entrada. Medido en ATR para ser portable entre símbolos.
      if(m_cfg.maxSpreadAtrMul > 0.0 && (ask - bid) > m_cfg.maxSpreadAtrMul * atrBase)
         return;

      //--- Control de exposición: una entrada nueva no puede llevar la diferencia entre
      //--- compras y ventas por encima del máximo.
      int buys, sells;
      CountOwnPositionsByType(m_cfg.magicNumber, buys, sells);

      bool buyBlocked  = (buys + 1 - sells) > m_cfg.maxImbalance;
      bool sellBlocked = (sells + 1 - buys) > m_cfg.maxImbalance;
      NoticeImbalanceBlock(buys, sells, buyBlocked, sellBlocked);

      double minEntryDistance = m_cfg.minEntryDistanceAtrMul * atrBase;
      bool   allowBuy  = !buyBlocked  && IsFarEnoughFromSameClass(true,  ask, minEntryDistance);
      bool   allowSell = !sellBlocked && IsFarEnoughFromSameClass(false, bid, minEntryDistance);
      if(!allowBuy && !allowSell)
         return;

      int    direction;
      double triggeredLevel;
      if(!m_signalEngine.Evaluate(m_repo, m_cfg.entryMode, m_cfg.baseTimeframe,
                                   m_cfg.touchToleranceAtrMul, atrBase, m_cfg.maxLevelScore,
                                   allowBuy, allowSell,
                                   m_volFilter, m_rsiFilter,
                                   direction, triggeredLevel))
         return;

      OpenPosition(direction);
     }
  };
//+------------------------------------------------------------------+

//==================================================================+
//| PUNTO DE ENTRADA - OnInit / OnDeinit / OnTick
//==================================================================+

CExpertAdvisor g_ea;

//+------------------------------------------------------------------+
//| Resuelve PERIOD_CURRENT al período real del gráfico               |
//+------------------------------------------------------------------+
ENUM_TIMEFRAMES ResolveTimeframe(ENUM_TIMEFRAMES tf)
  {
   return (tf == PERIOD_CURRENT) ? _Period : tf;
  }

//+------------------------------------------------------------------+
int OnInit(void)
  {
   SExpertConfig cfg;

   cfg.magicNumber            = InpMagicNumber;
   cfg.slippage               = InpSlippage;
   cfg.baseTimeframe          = ResolveTimeframe(InpBaseTimeframe);
   cfg.verboseLog             = InpVerboseLog;
   cfg.minEntryDistanceAtrMul = InpMinEntryDistanceAtr;
   cfg.maxSpreadAtrMul        = InpMaxSpreadAtr;

   cfg.barsToAnalyze = InpBarsToAnalyze;
   cfg.minTouches    = InpMinTouches;

   cfg.kdeBandwidthAtrMul = InpKdeBandwidthAtr;
   cfg.kdeGridNodes       = InpKdeGridNodes;
   cfg.minDensityRatio    = InpMinDensityRatio;
   cfg.zoneWidthAtrMul    = InpZoneWidthAtr;

   cfg.relevanceRangeAtrMul = InpRelevanceRangeAtr;
   cfg.minWeight            = InpMinWeight;
   cfg.distPenaltyLambda    = InpDistPenaltyLambda;
   cfg.touchExponent        = InpTouchExponent;
   cfg.minSigmaAtr          = InpMinSigmaAtr;
   cfg.timeDecayHalfLife    = InpTimeDecayHalfLife;

   cfg.tfExponent           = InpTfExponent;
   cfg.mergeToleranceAtrMul = InpMergeToleranceAtr;
   cfg.confluenceBonus      = InpConfluenceBonus;

   cfg.maxLinesAbove       = InpMaxLinesAbove;
   cfg.maxLinesBelow       = InpMaxLinesBelow;
   cfg.minSeparationAtrMul = InpMinSeparationAtr;

   cfg.entryMode            = InpEntryMode;
   cfg.touchToleranceAtrMul = InpTouchToleranceAtr;
   cfg.maxLevelScore        = InpMaxLevelScore;

   cfg.volumePeriod             = InpVolumePeriod;
   cfg.useRealVolumeIfAvailable = InpUseRealVolume;

   cfg.atrPeriod = InpAtrPeriod;

   cfg.maxImbalance = InpMaxImbalance;

   cfg.trailingTriggerAtrMul = InpTrailingTriggerAtrMultiplier;
   cfg.trailingAtrMul        = InpTrailingAtrMultiplier;
   cfg.trailingStepAtrMul    = InpTrailingStepAtrMultiplier;

   cfg.targetProfitPercent = InpTargetProfitPercent;

   cfg.lotMode          = InpLotMode;
   cfg.fixedLots        = InpFixedLots;
   cfg.capitalPerMinLot = InpCapitalPerMinLot;

   cfg.drawLevels      = InpDrawLevels;
   cfg.colorSupport    = InpColorSupport;
   cfg.colorResistance = InpColorResistance;

   if(!g_ea.Init(cfg))
     {
      Print("Error inicializando NP_Cobertura");
      return(INIT_FAILED);
     }

   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   g_ea.Deinit();
  }

//+------------------------------------------------------------------+
void OnTick(void)
  {
   g_ea.OnTick();
  }

//+------------------------------------------------------------------+
//| Un deal nuevo invalida la caché de beneficio cerrado del ciclo.   |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
      g_ea.OnDealAdded();
  }

//+------------------------------------------------------------------+
//| Criterio personalizado de optimización ("Custom max" en el        |
//| Probador): factor de recuperación (beneficio / drawdown máximo de |
//| equity). Pasadas con muy pocas operaciones no tienen significancia|
//| estadística y se descartan con 0.                                 |
//+------------------------------------------------------------------+
double OnTester(void)
  {
   double trades   = TesterStatistics(STAT_TRADES);
   double profit   = TesterStatistics(STAT_PROFIT);
   double equityDd = TesterStatistics(STAT_EQUITY_DD);

   if(trades < InpTesterMinTrades || profit <= 0.0)
      return 0.0;

   //--- Piso del drawdown en 1% del depósito: evita dividir por cero y que una pasada
   //--- con drawdown casi nulo (pocas operaciones afortunadas) domine el ranking.
   double ddFloor = 0.01 * TesterStatistics(STAT_INITIAL_DEPOSIT);
   return profit / MathMax(equityDd, ddFloor);
  }
//+------------------------------------------------------------------+
