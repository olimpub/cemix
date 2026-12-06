import pymssql

class DatabaseOperations:
    # EXECUTE [dbo].[spValidateLicensePlate] @PlateNo=''
    def Databasevalidate(self, plate_number):
        with pymssql.connect(server='HU-VP-MID01', user='', password='', database='Middleware_prod') as conn, conn.cursor(as_dict=True) as cursor:
            try:
                cursor.callproc('spValidateLicensePlate', (plate_number,))  
                # cursor.nextset() // ezzel valami szar
                # a row = cursor.fetchone() értéket kellett volna használni, a cursor.nextset() arra szolgál, hogy a következő eredményhalmazra lépjen, ha több eredményhalmaz van.
                # Adatbázis értékek
                for row in cursor:
                    # a fetchone() visszaadja az első oszlopot, úgyhogy ezután oszlop névvel lehet hivatkozni.
                    return_value = row[0]   
                    return_description = row[1]
                # Adatbázis értékek ellenőrzése
                if return_value == 1 and return_description == 'OK':
                    print(f"Rendszám OK!")
                else:
                    print(f"Rendszám nem egyezik")

            except pymssql.Error as e:
                print("Database error:", e)