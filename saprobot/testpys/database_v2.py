import pymssql

class DatabaseOperations:
    # EXECUTE [dbo].[spValidateLicensePlate] @PlateNo=''
    def Databasevalidate(self, plate_number):
        with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn:
            try:
                with conn.cursor(as_dict=True) as cursor:
                    cursor.callproc('spValidateLicensePlate', (plate_number,))
                    # Első sor lekérdezése azsqlből
                    row = cursor.fetchone()
                    
                    if row:
                        return_value = row['ReturnValue']
                        return_description = row['ReturnDescription']

                        # Adatbázis értékek ellenőrzése
                        if return_value == 1 and return_description == 'OK':
                            print(f"Rendszám OK!")
                        else:
                            print(f"Rendszám nem egyezik")
                    else:
                        print("Nincs visszaadott adat.")

            except pymssql.Error as e:
                print("Database error:", e)