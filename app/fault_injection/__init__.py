from .simulator import simular_falla

__all__ = ["simular_falla"]

'''
CHAOS INGINEERING

En la industria, esto se llama inyección de fallas y es la base de la ingeniería del caos (chaos engineering). 
Netflix la popularizó con Chaos Monkey, una herramienta que apagaba servidores al azar en producción para asegurarse de que el sistema resistiera.

Para tu demo, el valor es poder decir: "Voy a romper la app ahora mismo y veamos qué nos muestra Dynatrace", 
y que la traza muestre exactamente dónde y qué falló.
'''