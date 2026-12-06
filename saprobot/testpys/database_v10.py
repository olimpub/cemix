import pymssql

class DatabaseOperations:
    def Databasevalidate(self, plate_number):
        with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn:
            try:
                with conn.cursor(as_dict=True) as cursor:
                    cursor.callproc('spValidateLicensePlate', (plate_number,))
                    # SQL első sor lekérdezése
                    row = cursor.fetchone()
                    
                    if row:
                        return_value = row['ReturnValue']
                        return_description = row['ReturnDescription']

                        # Adatbázisból jött értékek tesztelése true/false
                        if return_value == 1 and return_description == 'OK':
                            print(f"Rendszám OK!")
                            return True
                        else:
                            print(f"Rendszám nem egyezik")
                            return False
                    else:
                        print("Nincs visszaadott adat.")
                        return False

            except pymssql.Error as e:
                print("Database error:", e)
                return False
