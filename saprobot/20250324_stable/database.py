import pymssql

# class DatabaseOperations:
#     def Databasevalidate(self, plate_number, dir_name):
#         try:
#             with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn:
#                 with conn.cursor() as cursor:
#                     # A rendszám és a feldolgozott mappa neve átadódik az adatbázisnak
#                     cursor.callproc('spValidateLicensePlate', (plate_number, dir_name))
#                     conn.commit()  # Adatbázis tranzakció végrehajtása (mentés)
#                     print(f"Adatbázis kapcsolat kész. Rendszám: {plate_number}, Mappa: {dir_name}")
#         except pymssql.Error as e:
#             print(f"Adatbázis hiba: {e}")

# ____________Spliteltem egyet felül a régi alul az új db kapcsolat____________

# class DatabaseOperations:
#     def Databasevalidate(self, plate_number, location_code, entry_type, success_flag):
#         try:
#             with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn:
#                 with conn.cursor() as cursor:
#                     cursor.callproc('spValidateLicensePlate', (plate_number, location_code, entry_type, success_flag))
#                     conn.commit()
#                     print(f"Sikeres feldolgozás. Adatok sikeresen feltöltve: Rendszám: {plate_number}, Gyár: {location_code}, Sorompó: {entry_type} Státusz:{success_flag}")
#         except pymssql.Error as e:
#             print(f"Adatbázis hiba történt a sikeres feldolgozás naplózásakor: {e}")

class DatabaseOperations:
    def Databasevalidate(self, plate_number, location_code, entry_type, success_flag):
        try:
            with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn:
                with conn.cursor() as cursor:
                    cursor.callproc('spValidateLicensePlateNo', (location_code, plate_number, entry_type, success_flag))
                    conn.commit()
                    print(f"Sikeres feltöltés. Rendszám: {plate_number}, Gyár: {location_code}, Sorompó száma: {entry_type}, Státusz: {success_flag}")
        except pymssql.Error as e:
            print(f"Adatbázis hiba történt a feltöltés során: {e}")

    # class DatabaseOperations:
    # def Databasevalidate(self, plate_number, location_code, entry_type, success_flag):
    #     try:
    #         with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn:
    #             with conn.cursor() as cursor:
    #                 cursor.callproc('spValidateLicensePlate', (plate_number, location_code, entry_type, success_flag))
    #                 output_param = cursor.fetchone()
    #                 print(f"Sikeres feldolgozás. Adatok feltöltve: Rendszám: {plate_number}, Gyár: {location_code}, Sorompó: {entry_type}, Státusz: {output_param['SuccessFlg']}")

    #     except pymssql.Error as e:
    #         print(f"Adatbázis hiba történt a sikeres feldolgozás naplózásakor: {e}")

    # def log_failure(self, location_code, entry_type, success_flag):
    #         try:
    #             with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn:
    #                 with conn.cursor() as cursor:
    #                     cursor.callproc('spValidateFailed', (location_code, entry_type, success_flag))
    #                     conn.commit()
    #                     print(f"Sikertelen feldolgozás. Adatok sikeresen feltöltve: Gyár: {location_code}, Sorompó: {entry_type} Státusz:{success_flag}")
    #         except pymssql.Error as e:
    #             print(f"Adatbázis hiba történt a sikertelen feldolgozás naplózásakor: {e}")

# class DatabaseOperations:
#     def Databasevalidate(self, plate_number, location_code, entry_type, success_flag):
#         # Az adatbázis kapcsolat kilőve, only print
#         print(f"Adatbázis kapcsolat tesztelve, rendszám felismerve: Rendszám: {plate_number}, Gyár: {location_code}, Sorompó: {entry_type} Státusz:{success_flag}")
#         return True
    
#     def log_failure(self, location_code, entry_type, success_flag):
#         print(f"Adatbázis kapcsolat tesztelve, sikertelen rendszám ellenőrzés: Gyár: {location_code}, Sorompó: {entry_type} Státusz:{success_flag}")
#         return True

