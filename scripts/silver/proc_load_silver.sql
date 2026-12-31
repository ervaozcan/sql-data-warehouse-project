/*
===============================================================================
Stored Procedure: Load Silver Layer (Bronze -> Silver)
===============================================================================
Sorgunun Amacı:
    Bronze katmanındaki ham verileri temizlemek, dönüştürmek ve
    Silver katmanına aktarmak için ETL sürecini gerçekleştirmek.

Gerçekleştirilen İşlemler:
    - Silver tablolarındaki mevcut verilerin silinmesi.
    - Tekrarlanan kayıtların kaldırılması.
    - Eksik ve hatalı verilerin düzenlenmesi.
    - Veri tiplerinin dönüştürülmesi.
    - Verilerin standartlaştırılması.
    - Temizlenen verilerin Silver katmanına yüklenmesi.
    - Veri yükleme sürelerinin hesaplanması.
    - Yükleme sırasında oluşabilecek hataların yakalanması.

Yükleme Yöntemi:
    Full Load (Truncate & Insert)

Parametreler:
    Herhangi bir parametre almamaktadır.

Kullanım:
      
===============================================================================
*/

CREATE OR ALTER PROCEDURE silver.load_silver AS
BEGIN

    -- Tablo bazında ve tüm yükleme sürecinde geçen süreyi
    -- hesaplamak için zaman değişkenleri tanımlıyoruz.

    DECLARE @start_time DATETIME,
            @end_time DATETIME,
            @batch_start_time DATETIME,
            @batch_end_time DATETIME;

    -- Yükleme sırasında oluşabilecek hataları kontrol etmek
    -- için TRY-CATCH yapısını kullanıyoruz.

    BEGIN TRY

        -- Tüm Silver yükleme işleminin başlangıç zamanını kaydediyoruz.
        SET @batch_start_time = GETDATE();

        PRINT '================================================';
        PRINT 'Loading Silver Layer';
        PRINT '================================================';

        PRINT '------------------------------------------------';
        PRINT 'Loading CRM Tables';
        PRINT '------------------------------------------------';

		-- ============================================================
		-- Loading silver.crm_cust_info
		-- ============================================================

		-- cst_id değeri NULL olan kayıtları filtreliyoruz.
		-- Aynı müşteriye ait birden fazla kayıt varsa en güncelini seçiyoruz.
		-- İsim ve soyisimlerdeki gereksiz boşlukları temizliyoruz.
		-- Medeni durum ve cinsiyet bilgilerini standartlaştırıyoruz.
		-- Eksik veya tanımlanamayan değerleri 'n/a' olarak belirliyoruz.

		-- Tablo yükleme işleminin başlangıç zamanını kaydediyoruz.
		SET @start_time = GETDATE();

		-- Silver tablosundaki mevcut verileri tamamen siliyoruz.
		-- Böylece her çalıştırmada eski verilerin üzerine kayıt eklenmesini önlüyoruz.
		PRINT '>> Truncating Table: silver.crm_cust_info';
		TRUNCATE TABLE silver.crm_cust_info;

		PRINT '>> Inserting Data Into: silver.crm_cust_info';

		INSERT INTO silver.crm_cust_info (
			cst_id,
			cst_key,
			cst_firstname,
			cst_lastname,
			cst_marital_status,
			cst_gndr,
			cst_create_date
		)
		
		SELECT
			cst_id,
			cst_key,
			TRIM(cst_firstname) AS cst_firstname, -- İsim ve soyisimdeki baştaki ve sondaki boşlukları temizliyoruz.
			TRIM(cst_lastname) AS cst_lastname,
            -- Medeni durum kodlarını okunabilir değerlere dönüştürüyoruz.
			CASE 
				WHEN UPPER(TRIM(cst_marital_status)) = 'S' THEN 'Single'
				WHEN UPPER(TRIM(cst_marital_status)) = 'M' THEN 'Married'
				ELSE 'n/a'
			END AS cst_marital_status, 
			CASE 
				WHEN UPPER(TRIM(cst_gndr)) = 'F' THEN 'Female'
				WHEN UPPER(TRIM(cst_gndr)) = 'M' THEN 'Male'
				ELSE 'n/a'
			END AS cst_gndr, -- Normalize gender values to readable format
			cst_create_date
		FROM (
			SELECT
				*,
			    -- Kayıtları müşteri ID'sine göre bölümlere ayırıyoruz.
                -- Her müşterinin kayıtlarını en yeni tarihten eskiye sıralıyoruz.
                -- En güncel kayda 1 sıra numarasını veriyoruz.
				ROW_NUMBER() OVER (PARTITION BY cst_id ORDER BY cst_create_date DESC) AS flag_last
			FROM bronze.crm_cust_info
			WHERE cst_id IS NOT NULL  -- Müşteri ID'si bulunmayan kayıtları hariç tutuyoruz.
		) t
		WHERE flag_last = 1; -- Select the most recent record per customer

		-- Yükleme işleminin bitiş zamanını kaydediyoruz.
		SET @end_time = GETDATE();

		-- Başlangıç ve bitiş arasındaki süreyi saniye olarak hesaplıyoruz.
        PRINT '>> Load Duration: ' + CAST(DATEDIFF(SECOND, @start_time, @end_time) AS NVARCHAR) + ' seconds';
        PRINT '>> -------------';

		-- ============================================================
        -- ============================================================
        -- Loading silver.crm_prd_info
        -- ============================================================

        -- Ürün anahtarından kategori ID'sini ve ürün kodunu ayrıştırıyoruz.
        -- CRM ve ERP sistemleri arasındaki kategori kodlarını standartlaştırıyoruz.
        -- CO_PE kategori kodunu CO_PD olarak düzeltiyoruz.
        -- Eksik ürün maliyetlerini 0 olarak belirliyoruz.
        -- Ürün grubu kodlarını okunabilir değerlere dönüştürüyoruz.
        -- Başlangıç tarihini DATE veri tipine dönüştürüyoruz.
        -- Bir sonraki ürün kaydının başlangıç tarihinden yararlanarak
        -- mevcut ürün kaydının bitiş tarihini hesaplıyoruz.

        SET @start_time = GETDATE();

        PRINT '>> Truncating Table: silver.crm_prd_info';
        TRUNCATE TABLE silver.crm_prd_info;

        PRINT '>> Inserting Data Into: silver.crm_prd_info';

        INSERT INTO silver.crm_prd_info (
            prd_id,
            cat_id,
            prd_key,
            prd_nm,
            prd_cost,
            prd_line,
            prd_start_dt,
            prd_end_dt
        )

        SELECT
            prd_id,

            -- Ürün anahtarının ilk 5 karakterinden kategori ID'sini alıyoruz.
            -- Tire karakterlerini alt çizgiye dönüştürüyoruz.
            -- Quality Check sonucunda CRM sistemindeki CO_PE kodunun
            -- ERP sistemindeki CO_PD koduyla eşleşmediğini tespit ettik.
            -- Her iki kod da pedal ürünlerini ifade ettiği için
            -- CO_PE kodunu CO_PD olarak standartlaştırıyoruz.
            -- Diğer kategori kodlarını değiştirmiyoruz.

            CASE
                WHEN REPLACE(SUBSTRING(prd_key, 1, 5), '-', '_') = 'CO_PE'
                    THEN 'CO_PD'
                ELSE REPLACE(SUBSTRING(prd_key, 1, 5), '-', '_')
            END AS cat_id,

            -- Kategori kodunu çıkararak ürünün kendi kodunu alıyoruz.
            SUBSTRING(prd_key, 7, LEN(prd_key)) AS prd_key,

            prd_nm,

            -- Ürün maliyeti NULL ise 0 olarak belirliyoruz.
            ISNULL(prd_cost, 0) AS prd_cost,

            -- Ürün grubu kodlarını okunabilir değerlere dönüştürüyoruz.
            -- Tanımlanamayan veya NULL değerleri n/a olarak belirliyoruz.
            CASE
                WHEN UPPER(TRIM(prd_line)) = 'M' THEN 'Mountain'
                WHEN UPPER(TRIM(prd_line)) = 'R' THEN 'Road'
                WHEN UPPER(TRIM(prd_line)) = 'S' THEN 'Other Sales'
                WHEN UPPER(TRIM(prd_line)) = 'T' THEN 'Touring'
                ELSE 'n/a'
            END AS prd_line,

            -- Tarih bilgisindeki saat kısmını kaldırıyoruz.
            CAST(prd_start_dt AS DATE) AS prd_start_dt,

            -- LEAD ile aynı ürünün bir sonraki başlangıç tarihini alıyoruz.
            -- Bu tarihten bir gün çıkararak mevcut kaydın bitiş tarihini buluyoruz.
            -- Sonraki kayıt bulunmuyorsa bitiş tarihi NULL kalır.
            CAST(
                DATEADD(
                    DAY, -1,
                    LEAD(prd_start_dt) OVER (
                        PARTITION BY prd_key
                        ORDER BY prd_start_dt
                    )
                ) AS DATE
            ) AS prd_end_dt

        FROM bronze.crm_prd_info;

        SET @end_time = GETDATE();

        PRINT '>> Load Duration: ' + CAST(DATEDIFF(SECOND, @start_time, @end_time) AS NVARCHAR) + ' seconds';
        PRINT '>> -------------';

		-- ============================================================
		-- Loading silver.crm_sales_details
		-- ============================================================

		-- Geçersiz tarih değerlerini NULL olarak belirliyoruz.
		-- Sayısal formatta tutulan tarihleri DATE veri tipine dönüştürüyoruz.
		-- Eksik, negatif veya tutarsız satış tutarlarını yeniden hesaplıyoruz.
		-- Geçersiz ürün fiyatlarını satış tutarı ve miktardan elde ediyoruz.
		-- Sıfıra bölme hatasını NULLIF ile önlüyoruz.

		SET @start_time = GETDATE();

		PRINT '>> Truncating Table: silver.crm_sales_details';
		TRUNCATE TABLE silver.crm_sales_details;

		PRINT '>> Inserting Data Into: silver.crm_sales_details';

		INSERT INTO silver.crm_sales_details (
			sls_ord_num,
			sls_prd_key,
			sls_cust_id,
			sls_order_dt,
			sls_ship_dt,
			sls_due_dt,
			sls_sales,
			sls_quantity,
			sls_price
		)

		SELECT 
			sls_ord_num,
			sls_prd_key,
			sls_cust_id,
		    -- Sipariş tarihi 0 veya 8 karakterden farklıysa NULL yapıyoruz.
            -- Geçerli tarihleri YYYYMMDD formatından DATE tipine dönüştürüyoruz.
			CASE 
				WHEN sls_order_dt = 0 OR LEN(sls_order_dt) != 8 THEN NULL
				ELSE CAST(CAST(sls_order_dt AS VARCHAR) AS DATE)
			END AS sls_order_dt,

			-- Gönderim tarihini kontrol ediyor ve DATE tipine dönüştürüyoruz.
			CASE 
				WHEN sls_ship_dt = 0 OR LEN(sls_ship_dt) != 8 THEN NULL
				ELSE CAST(CAST(sls_ship_dt AS VARCHAR) AS DATE)
			END AS sls_ship_dt,

			-- Teslimat tarihini kontrol ediyor ve DATE tipine dönüştürüyoruz.
			CASE 
				WHEN sls_due_dt = 0 OR LEN(sls_due_dt) != 8 THEN NULL
				ELSE CAST(CAST(sls_due_dt AS VARCHAR) AS DATE)
			END AS sls_due_dt,
			
			-- Satış tutarı eksik, sıfır, negatif veya hatalıysa miktar ile birim fiyatı çarparak yeniden hesaplıyoruz.
			CASE
				WHEN sls_sales IS NULL
					OR sls_sales <= 0
					OR sls_sales != sls_quantity * ABS(sls_price)
				THEN sls_quantity * ABS(sls_price)
				ELSE sls_sales
			END AS sls_sales,
			sls_quantity,

		    -- Birim fiyat eksik, sıfır veya negatifse satış tutarını ürün miktarına bölerek fiyatı hesaplıyoruz.
			CASE 
				WHEN sls_price IS NULL OR sls_price <= 0 
			    THEN sls_sales / NULLIF(sls_quantity, 0)
				ELSE sls_price  -- Derive price if original value is invalid
			END AS sls_price
		FROM bronze.crm_sales_details;
       
	    SET @end_time = GETDATE();
        
		PRINT '>> Load Duration: ' + CAST(DATEDIFF(SECOND, @start_time, @end_time) AS NVARCHAR) + ' seconds';
        PRINT '>> -------------';
	    -- ============================================================

	    PRINT '------------------------------------------------';
		PRINT 'Loading ERP Tables';
		PRINT '------------------------------------------------';
		
		-- ============================================================
		-- Loading silver.erp_cust_az12
		-- ============================================================

		-- Müşteri ID'sinin başında bulunan NAS ön ekini kaldırıyoruz.
		-- CRM müşteri tablosuyla eşleşebilmesi için ID formatını düzenliyoruz.
		-- Gelecekteki doğum tarihlerini geçersiz kabul ederek NULL yapıyoruz.
		-- Cinsiyet bilgilerini ortak bir formata dönüştürüyoruz.

		SET @start_time = GETDATE();

		PRINT '>> Truncating Table: silver.erp_cust_az12';
		TRUNCATE TABLE silver.erp_cust_az12;

		PRINT '>> Inserting Data Into: silver.erp_cust_az12';

		INSERT INTO silver.erp_cust_az12 (
			cid,
			bdate,
			gen
		)

		SELECT
			CASE
				WHEN cid LIKE 'NAS%' THEN SUBSTRING(cid, 4, LEN(cid)) -- Remove 'NAS' prefix if present
				ELSE cid
			END AS cid, 

			CASE
				WHEN bdate > GETDATE() THEN NULL
				ELSE bdate
			END AS bdate, -- Set future birthdates to NULL

			CASE
				WHEN UPPER(TRIM(gen)) IN ('F', 'FEMALE') THEN 'Female'
				WHEN UPPER(TRIM(gen)) IN ('M', 'MALE') THEN 'Male'
				ELSE 'n/a'
			END AS gen -- Normalize gender values and handle unknown cases
		FROM bronze.erp_cust_az12;
	    
		SET @end_time = GETDATE();
        
		PRINT '>> Load Duration: ' + CAST(DATEDIFF(SECOND, @start_time, @end_time) AS NVARCHAR) + ' seconds';
        PRINT '>> -------------';


		-- ============================================================
		-- Loading silver.erp_loc_a101
		-- ============================================================

		-- Müşteri ID'sindeki tire karakterlerini kaldırıyoruz.
		-- Ülke kodlarını tam ülke isimlerine dönüştürüyoruz.
		-- Boş ve NULL ülke bilgilerini 'n/a' olarak belirliyoruz.
		-- Ülke isimlerindeki gereksiz boşlukları temizliyoruz.

		SET @start_time = GETDATE();

		PRINT '>> Truncating Table: silver.erp_loc_a101';
		TRUNCATE TABLE silver.erp_loc_a101;

		PRINT '>> Inserting Data Into: silver.erp_loc_a101';

		INSERT INTO silver.erp_loc_a101 (
			cid,
			cntry
		)
		SELECT
			REPLACE(cid, '-', '') AS cid, 
			CASE
				WHEN TRIM(cntry) = 'DE' THEN 'Germany'
				WHEN TRIM(cntry) IN ('US', 'USA') THEN 'United States'
				WHEN TRIM(cntry) = '' OR cntry IS NULL THEN 'n/a'
				ELSE TRIM(cntry)
			END AS cntry -- Normalize and Handle missing or blank country codes
		FROM bronze.erp_loc_a101;

	    SET @end_time = GETDATE();

        PRINT '>> Load Duration: ' + CAST(DATEDIFF(SECOND, @start_time, @end_time) AS NVARCHAR) + ' seconds';
        PRINT '>> -------------';
		
		-- ============================================================
		-- Loading silver.erp_px_cat_g1v2
		-- ============================================================

		-- Ürün kategori ID'si, kategori, alt kategori ve bakım
		-- bilgilerini Bronze katmanından Silver katmanına aktarıyoruz.
		-- Bu sorguda ek bir veri dönüşümü uygulanmamaktadır.

		SET @start_time = GETDATE();

		PRINT '>> Truncating Table: silver.erp_px_cat_g1v2';
		TRUNCATE TABLE silver.erp_px_cat_g1v2;

		PRINT '>> Inserting Data Into: silver.erp_px_cat_g1v2';

		INSERT INTO silver.erp_px_cat_g1v2 (
			id,
			cat,
			subcat,
			maintenance
		)

		SELECT
			id,
			cat,
			subcat,
			maintenance
		FROM bronze.erp_px_cat_g1v2;

		SET @end_time = GETDATE();

		PRINT '>> Load Duration: ' + CAST(DATEDIFF(SECOND, @start_time, @end_time) AS NVARCHAR) + ' seconds';
        PRINT '>> -------------';

		-- Tüm Silver tablolarının yüklenmesi tamamlandığında işlemin bitiş zamanını kaydediyoruz.
		SET @batch_end_time = GETDATE();

		PRINT '=========================================='
		PRINT 'Loading Silver Layer is Completed';
        PRINT '   - Total Load Duration: ' + CAST(DATEDIFF(SECOND, @batch_start_time, @batch_end_time) AS NVARCHAR) + ' seconds';
		PRINT '=========================================='
		
	END TRY

	BEGIN CATCH
		-- ETL işlemi sırasında yakalanabilen bir hata oluşursa hata bilgilerini Messages ekranında gösteriyoruz.
		PRINT '=========================================='
		PRINT 'ERROR OCCURED DURING LOADING BRONZE LAYER'
		PRINT 'Error Message' + ERROR_MESSAGE();
		PRINT 'Error Message' + CAST (ERROR_NUMBER() AS NVARCHAR);
		PRINT 'Error Message' + CAST (ERROR_STATE() AS NVARCHAR);
		PRINT '=========================================='
	END CATCH
END
