# midifix

Script PowerShell para reparar y diagnosticar problemas MIDI/audio en Windows.

## Uso rapido

Abre PowerShell como Administrador y ejecuta:

```powershell
powershell -ExecutionPolicy Bypass -File .\Rescate-MidiAudio.ps1
```

Simular sin modificar nada:

```powershell
powershell -ExecutionPolicy Bypass -File .\Rescate-MidiAudio.ps1 -WhatIf
```

Generar solo un reporte de diagnostico:

```powershell
powershell -ExecutionPolicy Bypass -File .\Rescate-MidiAudio.ps1 -DiagnosticoSolo
```

Opciones utiles:

- `-GenerarReporte`: guarda un reporte al finalizar la reparacion.
- `-OmitirPurgaUsb`: no remueve instancias PnP USB/MIDI/audio.
- `-ForzarPurgaUsb`: permite remover dispositivos activos; usalo solo despues de desconectar el cable fisico.
- `-ReiniciarAudio`: reinicia servicios multimedia si estan corriendo.
- `-SinPausas`: evita prompts interactivos.
